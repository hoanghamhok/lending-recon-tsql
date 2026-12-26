# Đối soát và Data Mart cho vay (SQL Server, T-SQL)

Mỗi tối, một công ty cho vay phải trả lời: tiền khách đã trả có thật sự về đủ không, và danh mục nợ đang tốt lên hay xấu đi. Project này nạp dữ liệu từ ba hệ thống, đối soát từng giao dịch, phân bổ tiền thu vào phí, lãi, gốc, rồi dựng Data Mart cho báo cáo. Toàn bộ nghiệp vụ nằm trong stored procedure.

Công ty và dữ liệu là **giả lập**. Bộ sinh dữ liệu cài sẵn lỗi vào ba nguồn và giữ lại đáp án, nhờ vậy đo được đối soát tìm đúng bao nhiêu.

![Trang đối soát](docs/doi-soat.jpg)

## Kết quả

Trên 30.000 hợp đồng, 208.020 phiếu thu, 135.442 giao dịch cổng thanh toán và 417.562 dòng sổ kế toán:

| | |
|---|---|
| Lỗi đang mở ngày 25/12/2026, thuộc 12 loại | tìm được **1.134 trên 1.134**, không báo nhầm |
| Nếu chỉ ghép theo mã phiếu thu (riêng phía cổng thanh toán) | báo nhầm 159, bỏ sót 200 |
| Chênh lệch giữa hai bên chưa giải thích được | **0 đồng**, ở cả 26 ngày |
| Dư nợ, quá hạn, nhóm nợ | khớp từng hợp đồng với một cách tính độc lập bằng Python, trên bộ test 1.500 hợp đồng |
| Chạy một ngày | 6 đến 10 giây khi máy rảnh |

Tỷ lệ 100% là trên dữ liệu giả lập, nơi các kiểu lỗi đã biết trước. Dữ liệu thật sẽ có kiểu lỗi khác.

## Luồng dữ liệu

```mermaid
flowchart LR
    A[Hệ thống cho vay] --> R
    B[Cổng thanh toán] --> R
    C[Sổ kế toán] --> R
    R[(raw<br/>chuỗi, như file)] -- "kiểm tra, loại dòng hỏng" --> K[(core<br/>đúng kiểu, có khoá)]
    K -- "phân bổ, chụp dư nợ" --> M[(mart)]
    K -- "đối soát ba bên" --> E[(rec)]
    E --> M
    M --> P[Power BI, Superset, Streamlit]
```

`etl.usp_run_day` chạy cả chuỗi cho một ngày. Mọi thay đổi từ `core` trở đi nằm trong một transaction: lỗi giữa chừng thì ngày đó coi như chưa chạy, và chạy lại ngày gần nhất không làm đổi kết quả.

## Yêu cầu của JD và chỗ xem code

| Yêu cầu | Chỗ xem |
|---|---|
| Stored Procedure | [`sql/02_load.sql`](sql/02_load.sql) đến [`sql/05_run_day.sql`](sql/05_run_day.sql) |
| View, Data Mart | [`sql/06_views.sql`](sql/06_views.sql), schema `mart` trong [`sql/01_tables.sql`](sql/01_tables.sql) |
| Đối soát dữ liệu | [`sql/04_reconcile.sql`](sql/04_reconcile.sql) |
| CTE, Window Function | [`sql/03_allocate.sql`](sql/03_allocate.sql), ma trận dịch chuyển nhóm nợ trong [`sql/06_views.sql`](sql/06_views.sql) |
| Execution plan, index | [`tuning/`](tuning), kèm file `.sqlplan` mở được bằng SSMS |
| Nghiệp vụ tín dụng | phân bổ phí, lãi, gốc; số ngày quá hạn; nhóm nợ 1 đến 5 |
| Power BI, Superset | [`docs/power-bi.md`](docs/power-bi.md) |

## Chạy thử

Cần Docker, Python 3.12 và khoảng 4 GB RAM trống. Trong PowerShell, tại thư mục này:

```powershell
python -m venv .venv
.venv\Scripts\python -m pip install -r requirements.txt
.venv\Scripts\python run.py up       # bật SQL Server, tự tạo mật khẩu trong .env
.venv\Scripts\python run.py all      # sinh dữ liệu và chạy 26 lần nạp, khoảng 8 phút
.venv\Scripts\python -m streamlit run dashboard/app.py
.venv\Scripts\python run.py stop     # tắt, dữ liệu vẫn còn
```

Nên tắt bằng `run.py stop` thay vì `docker stop`: SQL Server trong container không phản ứng với tín hiệu tắt của Docker nên sẽ bị ngắt đột ngột.

Muốn nhanh hơn: `run.py all --loans 5000`. Kết nối bằng SSMS hoặc Azure Data Studio: `127.0.0.1,14333`, tài khoản `sa`, mật khẩu trong file `.env`, database `lending`.

## Đối soát làm thế nào

1. **Ghép theo mã phiếu thu.** Một phiếu có nhiều giao dịch thì giữ giao dịch khớp tiền nhất, phần còn lại là trùng.
2. **Phần chưa ghép được thì ghép theo hợp đồng, số tiền và thời gian.** Hai bên phải cùng chọn nhau, để hai lần trả bằng nhau trong một ngày không bị ghép chéo. Cặp ghép kiểu này được đánh dấu để người kiểm tra xác nhận.
3. **Giao dịch từ 23h chưa thấy ở cổng thì chờ**, vì cổng gửi nó trong file hôm sau.
4. **Tổng kiểm soát.** Chênh lệch tổng hai bên phải bằng đúng tổng các lệch chi tiết cộng phần đang chờ. Dư một đồng là procedure báo lỗi và cả ngày bị hoàn tác.

Lệch nào ngày sau tự hết (ví dụ kế toán ghi bù) thì tự đóng. Lệch đóng bằng tay phải có lý do và chỉ mở lại khi số tiền đổi.

## Tối ưu truy vấn

Đo trên bản sao 1.040.100 phiếu thu, dữ liệu đã nằm trong bộ nhớ, SQL Server 2022 giới hạn 3 GB RAM. Chạy lại: `python tuning/run_tuning.py`.

| Ca | Vấn đề | Trang đọc | Thời gian |
|---|---|---|---|
| [Hàm trên cột](tuning/1_ham_tren_cot) | `CONVERT(varchar(7), paid_at, 120) = '2026-11'` buộc quét cả bảng. Đổi thành khoảng ngày và thêm index phủ | 19.983 → 253 | 135 → 27 ms |
| [Luỹ kế bằng tự join](tuning/2_luy_ke_tu_join) | Mỗi dòng cộng lại mọi dòng trước nó. Đổi thành `SUM() OVER` | 6.373.974 → 4.402 | 5.000 → 219 ms |
| [Tham số tuỳ chọn](tuning/3_tham_so_tuy_chon) | `@x IS NULL OR cot = @x` cho ra một plan dùng chung cho mọi trường hợp. Chỉ ghép điều kiện nào có thật | 19.983 → 21 | 40 → 0,1 ms |

Ở ca thứ hai, riêng index đã đưa thời gian xuống khoảng 1.250 ms mà không sửa câu lệnh; window function làm nốt phần còn lại.

## Kiểm thử

```powershell
.venv\Scripts\python -m pytest       # 16 test, khoảng 1 phút, cần SQL Server đang chạy
```

Test so kết quả SQL với đáp án của bộ sinh dữ liệu và với [`tests/oracle.py`](tests/oracle.py), một cách tính bằng Python không dùng chung code. Để chắc test có tác dụng, tôi cố tình làm sai sáu chỗ trong SQL (bỏ qua phiếu huỷ, bỏ mốc 23h, ghép không cần hai bên cùng chọn...). Cả sáu lần kết quả đều lệch so với đáp án hoặc procedure tự dừng.

## Giới hạn

- Dữ liệu giả lập. Cách phân nhóm nợ mô phỏng quy định của Ngân hàng Nhà nước, không dùng cho báo cáo thật.
- Không có xoá nợ, nên tỷ lệ nợ nhóm 3 đến 5 chỉ tăng theo thời gian.
- Không có tất toán trước hạn, lãi phạt chậm trả hay thanh lý tài sản.
- Mỗi ngày đối soát lại toàn bộ lịch sử: đơn giản và luôn đúng, nhưng với hàng chục triệu phiếu thu thì nên chỉ xét giao dịch mới và các lệch còn mở.
- Các view chưa được nối thử với Power BI hay Superset, mới dùng với dashboard Streamlit.
