"""Dashboard đối soát và danh mục nợ. Chỉ đọc các view trong schema mart, giống như Power BI.

    streamlit run dashboard/app.py
"""
import sys
from pathlib import Path

import pandas as pd
import plotly.graph_objects as go
import streamlit as st

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import db  # noqa: E402

BLUE, ORANGE, INK, MUTED, GRID = "#257de0", "#f47230", "#191919", "#666666", "#e8e8e8"
SIDES = {"GW": "Cổng thanh toán", "GL": "Sổ kế toán"}

st.set_page_config(page_title="Đối soát tín dụng", layout="wide")


@st.cache_data(ttl=60)
def read(sql: str) -> pd.DataFrame:
    with db.connect(as_dict=True) as conn:
        frame = pd.DataFrame(db.query(conn, sql))
    for column in frame.columns:
        if frame[column].map(type).astype(str).str.contains("Decimal").any():
            frame[column] = frame[column].astype(float)
    return frame


def vn(x, digits=0) -> str:
    return f"{x:,.{digits}f}".replace(",", " ").replace(".", ",").replace(" ", ".")


def billions(x) -> str:
    return vn(x / 1e9, 1) + " tỷ"


def style(fig: go.Figure, height=320, legend=False) -> go.Figure:
    fig.update_layout(height=height, margin=dict(l=8, r=24, t=8, b=8), plot_bgcolor="white", paper_bgcolor="white", bargap=0.35,
                      font=dict(color=INK, size=13), showlegend=legend, legend=dict(orientation="h", y=1.12, x=0),
                      hoverlabel=dict(bgcolor="white", font_color=INK), separators=",.")
    fig.update_xaxes(gridcolor=GRID, zeroline=False, tickfont_color=MUTED)
    fig.update_yaxes(gridcolor=GRID, zeroline=False, tickfont_color=MUTED)
    return fig


def bars(frame, label, value, text, hover) -> go.Figure:
    fig = go.Figure(go.Bar(x=frame[value], y=frame[label], orientation="h", marker=dict(color=BLUE, cornerradius=4), text=text,
                           textposition="outside", textfont_color=INK, cliponaxis=False, hovertemplate=hover + "<extra></extra>"))
    fig = style(fig, height=max(220, 30 * len(frame) + 30))
    fig.update_xaxes(visible=False)
    fig.update_yaxes(autorange="reversed", showgrid=False, tickfont_color=INK)
    return fig


def show(fig):
    st.plotly_chart(fig, width="stretch", config={"displayModeBar": False})


def reconciliation():
    summary = read("SELECT * FROM mart.v_recon_summary ORDER BY run_date, side")
    items = read("SELECT * FROM mart.v_break WHERE status = 'OPEN' ORDER BY severity, ABS(lms_amount - other_amount) DESC")
    latest = summary[summary.run_date == summary.run_date.max()]
    st.caption(f"Số liệu đến hết ngày {summary.run_date.max():%d/%m/%Y}")

    a, b, c, d = st.columns(4)
    a.metric("Lệch đang mở", vn(len(items)))
    b.metric("Mức nghiêm trọng cao", vn((items.severity == 1).sum()))
    c.metric("Tổng giá trị lệch", billions((items.lms_amount - items.other_amount).abs().sum()))
    d.metric("Chênh lệch chưa giải thích", vn(latest.unexplained_amount.abs().sum()) + " đ",
             help="Tổng hai bên lệch bao nhiêu thì các lệch chi tiết phải cộng lại đúng bấy nhiêu")

    left, right = st.columns(2)
    with left:
        st.subheader("Số lệch theo loại")
        by_type = items.groupby(["break_type", "description"]).size().reset_index(name="n").sort_values("n", ascending=False)
        show(bars(by_type, "break_type", "n", by_type.n.map(vn), "%{y}: %{x} lệch"))
    with right:
        st.subheader("Số lệch đang mở theo ngày")
        fig = go.Figure()
        for side, color in (("GW", BLUE), ("GL", ORANGE)):
            s = summary[summary.side == side]
            fig.add_scatter(x=s.run_date, y=s.break_count, name=SIDES[side], mode="lines", line=dict(color=color, width=2),
                            hovertemplate="%{y} lệch")
            fig.add_annotation(x=s.run_date.iloc[-1], y=s.break_count.iloc[-1], text=vn(s.break_count.iloc[-1]), showarrow=False,
                               xanchor="left", xshift=6, font_color=INK)
        fig.update_layout(hovermode="x unified")
        fig = style(fig, 390, legend=True)
        fig.update_yaxes(rangemode="tozero")
        fig.update_xaxes(tickformat="%d/%m", showgrid=False)
        show(fig)

    st.subheader("Danh sách cần xử lý")
    f1, f2, f3 = st.columns(3)
    side = f1.selectbox("Đối soát với", ["Tất cả", *SIDES.values()])
    kind = f2.selectbox("Loại lệch", ["Tất cả", *sorted(items.break_type.unique())])
    age = f3.selectbox("Tuổi lệch (ngày)", ["Tất cả", "0-1", "2-7", "8-30", ">30"])
    view = items
    if side != "Tất cả":
        view = view[view.side.map(SIDES) == side]
    if kind != "Tất cả":
        view = view[view.break_type == kind]
    if age != "Tất cả":
        view = view[view.age_bucket == age]
    st.dataframe(view[["break_type", "description", "ref_key", "contract_code", "branch_code", "event_date", "lms_amount", "other_amount",
                       "diff_amount", "age_days"]], hide_index=True, height=360,
                 column_config={"break_type": "Loại", "description": "Ý nghĩa", "ref_key": "Mã", "contract_code": "Hợp đồng", "branch_code": "PGD",
                                "event_date": st.column_config.DateColumn("Ngày", format="DD/MM/YYYY"),
                                "lms_amount": st.column_config.NumberColumn("Cho vay (đ)", format="localized"),
                                "other_amount": st.column_config.NumberColumn("Bên kia (đ)", format="localized"),
                                "diff_amount": st.column_config.NumberColumn("Chênh (đ)", format="localized"), "age_days": "Tuổi (ngày)"})


def portfolio():
    monthly = read("SELECT * FROM mart.v_portfolio_monthly ORDER BY snapshot_date")
    latest = read("SELECT * FROM mart.v_portfolio_latest")
    now, before = monthly.iloc[-1], monthly.iloc[-2]
    st.caption(f"Số liệu đến hết ngày {now.snapshot_date:%d/%m/%Y}, so với {before.snapshot_date:%d/%m/%Y}")
    a, b, c, d = st.columns(4)
    a.metric("Dư nợ gốc", billions(now.outstanding), billions(now.outstanding_change))
    b.metric("Tỷ lệ nợ nhóm 3 đến 5", vn(now.bad_debt_pct, 2) + "%", vn(now.bad_debt_pct - before.bad_debt_pct, 2) + " điểm %", delta_color="inverse")
    c.metric("Tiền đang quá hạn", billions(now.overdue_amount), billions(now.overdue_amount - before.overdue_amount), delta_color="inverse")
    d.metric("Hợp đồng còn dư nợ", vn(now.loans))

    left, right = st.columns(2)
    with left:
        st.subheader("Dư nợ gốc cuối tháng (tỷ đồng)")
        fig = go.Figure(go.Bar(x=monthly.snapshot_date, y=monthly.outstanding / 1e9, marker=dict(color=BLUE, cornerradius=4),
                               hovertemplate="%{x|%d/%m/%Y}: %{y:,.1f} tỷ<extra></extra>"))
        fig = style(fig)
        fig.update_xaxes(type="category", tickvals=list(monthly.snapshot_date)[::3], ticktext=[f"{d:%m/%y}" for d in monthly.snapshot_date][::3], showgrid=False)
        show(fig)
    with right:
        st.subheader("Tỷ lệ nợ nhóm 3 đến 5 (% dư nợ)")
        fig = go.Figure(go.Scatter(x=monthly.snapshot_date, y=monthly.bad_debt_pct, mode="lines", line=dict(color=BLUE, width=2),
                                   hovertemplate="%{x|%d/%m/%Y}: %{y:,.2f}%<extra></extra>"))
        fig = style(fig)
        fig.update_yaxes(rangemode="tozero", ticksuffix="%")
        fig.update_xaxes(tickformat="%m/%y", showgrid=False)
        show(fig)

    left, right = st.columns(2)
    with left:
        st.subheader("Dịch chuyển nhóm nợ tháng gần nhất")
        move = read("SELECT * FROM mart.v_debt_migration WHERE from_date = (SELECT MAX(from_date) FROM mart.v_debt_migration)")
        table = move.pivot(index="from_group", columns="to_group", values="pct_of_group").reindex(columns=range(6)).fillna(0)
        names = ["Tất toán"] + [f"Nhóm {i}" for i in range(1, 6)]
        fig = go.Figure(go.Heatmap(z=table.values, x=names, y=[f"Nhóm {i}" for i in table.index], xgap=2, ygap=2, showscale=False,
                                   colorscale=[[0, "#f4f8fd"], [0.5, "#84b9f3"], [1, "#519ced"]], texttemplate="%{z:,.1f}%", textfont_color=INK,
                                   hovertemplate="Từ %{y} sang %{x}: %{z:,.1f}%<extra></extra>"))
        fig = style(fig)
        fig.update_yaxes(autorange="reversed", showgrid=False)
        fig.update_xaxes(side="top", showgrid=False)
        show(fig)
        st.caption(f"Mỗi hàng: hợp đồng ở nhóm đó ngày {move.from_date.iloc[0]:%d/%m/%Y} đã sang nhóm nào sau một tháng")
    with right:
        st.subheader("Tỷ lệ nợ nhóm 3 đến 5 theo tỉnh")
        province = latest.assign(bad=latest.outstanding.where(latest.debt_group >= 3, 0)).groupby("province_name")[["bad", "outstanding"]].sum()
        province["pct"] = 100 * province.bad / province.outstanding
        province = province.sort_values("pct", ascending=False).reset_index()
        show(bars(province, "province_name", "pct", province.pct.map(lambda v: vn(v, 1) + "%"), "%{y}: %{x:,.2f}%"))


def operations():
    batches = read("""SELECT TOP 30 b.business_date, b.status, DATEDIFF(millisecond, b.started_at, b.finished_at) / 1000.0 AS seconds,
                      (SELECT COUNT(*) FROM etl.reject r WHERE r.business_date = b.business_date) AS rejects, b.error_message
                      FROM etl.batch b ORDER BY batch_id DESC""")
    steps = read("""SELECT s.step_name, AVG(s.duration_ms * 1.0) AS ms FROM etl.step_log s JOIN etl.batch b ON b.batch_id = s.batch_id
                    WHERE b.status = 'SUCCESS' AND b.business_date > '2026-11-30' GROUP BY s.step_name ORDER BY ms DESC""")
    st.subheader("Thời gian trung bình mỗi bước (mili giây, các ngày của tháng 12)")
    show(bars(steps, "step_name", "ms", steps.ms.map(vn), "%{y}: %{x:,.0f} ms"))
    left, right = st.columns([3, 2])
    left.subheader("Các lần chạy gần nhất")
    left.dataframe(batches, hide_index=True, column_config={
        "business_date": st.column_config.DateColumn("Ngày", format="DD/MM/YYYY"), "status": "Kết quả",
        "seconds": st.column_config.NumberColumn("Giây", format="%.1f"), "rejects": "Dòng bị loại", "error_message": "Lỗi"})
    right.subheader("Dòng bị loại theo lý do")
    right.dataframe(read("SELECT source_name, reason, COUNT(*) AS n FROM etl.reject GROUP BY source_name, reason ORDER BY n DESC"), hide_index=True,
                    column_config={"source_name": "Nguồn", "reason": "Lý do", "n": "Số dòng"})


st.title("Đối soát và danh mục cho vay")
for tab, page in zip(st.tabs(["Đối soát", "Danh mục nợ", "Vận hành"]), (reconciliation, portfolio, operations)):
    with tab:
        page()
