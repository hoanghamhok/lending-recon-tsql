CREATE OR ALTER PROCEDURE etl.usp_log_step @batch_id int, @step varchar(60), @from datetime2(3), @rows int = NULL
AS
    INSERT etl.step_log (batch_id, step_name, row_count, duration_ms)
    VALUES (@batch_id, @step, @rows, DATEDIFF(millisecond, @from, SYSDATETIME()));
GO

/* Chạy trọn một ngày. Mọi thay đổi từ core trở đi nằm trong một transaction: lỗi giữa chừng thì ngày đó coi như chưa chạy.
   Chỉ được chạy lại ngày gần nhất hoặc chạy ngày mới hơn, vì đối soát và ảnh chụp phụ thuộc vào thứ tự ngày. */
CREATE OR ALTER PROCEDURE etl.usp_run_day @business_date date, @folder varchar(200), @month_end_history bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @batch_id int, @t datetime2(3), @lock int, @last date, @n int;

    EXEC @lock = sp_getapplock @Resource = 'etl.run_day', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0;
    IF @lock < 0 THROW 50010, N'Một lần chạy khác đang diễn ra', 1;

    BEGIN TRY
        SELECT @last = MAX(business_date) FROM etl.batch WHERE status = 'SUCCESS';
        IF @business_date < @last THROW 50011, N'Không chạy lại được ngày cũ hơn ngày gần nhất đã chạy', 1;

        INSERT etl.batch (business_date) VALUES (@business_date);
        SET @batch_id = SCOPE_IDENTITY();

        SET @t = SYSDATETIME();
        EXEC etl.usp_load_raw @folder;
        EXEC etl.usp_log_step @batch_id, 'load_raw', @t;

        BEGIN TRANSACTION;
            SET @t = SYSDATETIME();
            EXEC etl.usp_load_core @business_date;
            SELECT @n = COUNT(*) FROM core.payment WHERE source_date = @business_date;
            EXEC etl.usp_log_step @batch_id, 'load_core', @t, @n;

            SET @t = SYSDATETIME();
            EXEC core.usp_allocate_payments @business_date;
            EXEC etl.usp_log_step @batch_id, 'allocate_payments', @t;

            SET @t = SYSDATETIME();
            IF @month_end_history = 1
            BEGIN
                DECLARE @m date = (SELECT EOMONTH(MIN(disbursed_on)) FROM core.loan);
                WHILE @m < @business_date
                BEGIN
                    EXEC mart.usp_build_snapshot @m;
                    SET @m = EOMONTH(@m, 1);
                END;
            END;
            EXEC mart.usp_build_snapshot @business_date;
            SELECT @n = COUNT(*) FROM mart.fact_loan_snapshot WHERE snapshot_date = @business_date;
            EXEC etl.usp_log_step @batch_id, 'build_snapshot', @t, @n;

            SET @t = SYSDATETIME();
            EXEC rec.usp_reconcile @business_date;
            SELECT @n = COUNT(*) FROM rec.break_item WHERE status = 'OPEN';
            EXEC etl.usp_log_step @batch_id, 'reconcile', @t, @n;
        COMMIT;

        UPDATE etl.batch SET status = 'SUCCESS', finished_at = SYSDATETIME() WHERE batch_id = @batch_id;
        EXEC sp_releaseapplock @Resource = 'etl.run_day', @LockOwner = 'Session';
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        UPDATE etl.batch SET status = 'FAILED', finished_at = SYSDATETIME(), error_message = ERROR_MESSAGE() WHERE batch_id = @batch_id;
        EXEC sp_releaseapplock @Resource = 'etl.run_day', @LockOwner = 'Session';
        THROW;
    END CATCH;
END;
GO
