# Nối với Power BI hoặc Superset

Người xem báo cáo chỉ cần quyền trên schema `mart`. Tạo tài khoản riêng, đừng dùng `sa`:

```sql
USE lending;
CREATE LOGIN bi_reader WITH PASSWORD = '<mật khẩu của bạn>';
CREATE USER bi_reader FOR LOGIN bi_reader;
ALTER ROLE report_reader ADD MEMBER bi_reader;
```

**Power BI Desktop:** Get Data → SQL Server, server `127.0.0.1,14333`, database `lending`, chọn các bảng và view trong `mart`.

**Superset:** `mssql+pymssql://bi_reader:<mật khẩu>@<máy chủ>:14333/lending`

## Mô hình

| Bảng fact | Nối với | Theo cột |
|---|---|---|
| `fact_loan_snapshot` | `dim_loan`, `dim_date` | `contract_code`, `snapshot_date` = `date_key` |
| `fact_payment` | `dim_loan`, `dim_date` | `contract_code`, `paid_date` = `date_key` |
| `v_break` | `dim_loan`, `dim_date` | `contract_code`, `event_date` = `date_key` |

`fact_loan_snapshot` là ảnh chụp theo ngày, nên **không được cộng dư nợ của nhiều ngày**. Trong DAX:

```dax
Dư nợ cuối kỳ =
CALCULATE ( SUM ( fact_loan_snapshot[outstanding_principal] ), LASTDATE ( fact_loan_snapshot[snapshot_date] ) )

Tỷ lệ nợ xấu =
DIVIDE ( CALCULATE ( [Dư nợ cuối kỳ], fact_loan_snapshot[debt_group] >= 3 ), [Dư nợ cuối kỳ] )
```
