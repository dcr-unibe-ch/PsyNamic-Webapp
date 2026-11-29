from collections import OrderedDict
from typing import Optional

import dash_bootstrap_components as dbc
from dash import dcc, html

from components.graphs import bar_chart, box_plot_graph
from components.layout import studies_display
from data.dosage_norm import remove_several_substances_dosages
from data.queries import (get_all_labels, get_dosage_samples, get_freq_grouped,
                          get_ids, get_predictions_by_ids)
from style.colors import get_color_mapping


def build_dosage_graph(include_study_protocols: bool = True) -> tuple[html.Div | html.P, list[int]]:
    """Build dosage graph container and corresponding study IDs."""
    df = remove_several_substances_dosages(
        get_dosage_samples(include_study_protocols=include_study_protocols)
    )
    if df is None or df.empty:
        return html.P("No absolute dosage data available."), []

    substance_labels = sorted(df["Substance"].unique().tolist())
    col_map = get_color_mapping("Substances", substance_labels)

    substances = sorted(df["Substance"].dropna().unique().tolist())
    lsd_subs = ["LSD"]
    ibogaine_subs = ["Ibogaine"]
    rest_subs = [s for s in substances if s not in lsd_subs + ibogaine_subs]

    graphs = []
    groups = [ibogaine_subs, rest_subs, lsd_subs]
    ids = set()

    for i, subs in enumerate(groups):
        sub_df = df[df["Substance"].isin(subs)]
        if sub_df.empty:
            continue

        h = 200 if subs in (ibogaine_subs, lsd_subs) else 700
        add_ann = subs not in (ibogaine_subs, lsd_subs)
        plot_id = {"type": "dosage-box-plot", "index": i}
        ids.update(sub_df["Study_ID"].unique().tolist())

        g = box_plot_graph(
            sub_df,
            x="Substance",
            y="Dosage_mg",
            title="",
            x_label="Substance",
            y_label="Dosage (mg)",
            group=None,
            color_mapping=col_map,
            height=h,
            add_annotation=add_ann,
            id=plot_id,
        )
        graphs.append(g)

    if not graphs:
        return html.P("No absolute dosage data available."), []

    rows = [
        dbc.Row(
            dbc.Col(g, width=12),
            className="py-0",
            style={"marginBottom": "0px"},
        )
        for g in graphs
    ]
    return html.Div(rows, style={"marginTop": "6px"}), sorted(ids)


def view_layout(
    title: str,
    graph: dcc.Graph | html.Div,
    page_key: str,
    active_filters: OrderedDict,
    active_infos: OrderedDict,
    ids: Optional[list[int]] = None,
    protocol_toggle_enabled: bool = True,
) -> html.Div:
    """Generates the standardized view wrapper containing a title, graph, and study list.

    Args:
        title: Page heading display text.
        graph: Dash Graph component or HTML container displaying data visualizations.
        page_key: Unique identifier for the page context.
        active_filters: Ordered dictionary mapping filter keys to active values.
        active_infos: Ordered dictionary mapping info keys to active values.
        ids: Optional list of filtered study database IDs.

    Returns:
        A Dash html.Div component structuring the view.
    """
    return html.Div([
        html.H1(title, className="my-4"),

        graph,

        dbc.Button(
            "Reset selection",
            id="reset-btn",
            color="secondary",
            className="mb-3",
        ),

        studies_display(
            page_key=page_key,
            ids=ids,
            filters=active_filters,
            infos=active_infos,
            toggle_index="insight-chart",
            protocol_toggle_enabled=protocol_toggle_enabled,
        ),

        dcc.Store(
            id="default-view-ids",
            data=ids,
            storage_type="memory",
        ),

        dcc.Store(
            id="default-view-figure",
            data=graph.figure,
            storage_type="memory",
        ),
    ])

def rct_view() -> html.Div:
    """Renders the view analyzing Randomized Controlled Trials (RCTs) vs. Systematic Reviews per substance.

    Returns:
        A Dash html.Div component with RCT frequency visualization and study lists.
    """
    title = (
        "Assessing evidence volume: How many Randomized Controlled Trials (RCTs) "
        "and Systematic Reviews are there per substance?"
    )
    task = "Study Type"
    key = "rct-view"
    labels = [
        "Randomized-controlled trial (RCT)", "Systematic review/meta-analysis", "Other"]
    group_task = "Substances"
    graph_title = "Number of RCTs and Systematic Reviews per Substance"

    color_mapping = get_color_mapping(task, labels)
    data_rct_freq = get_freq_grouped(
        task,
        group_task,
        labels=labels,
        aggregate=True,
    )

    graph = bar_chart(
        data = data_rct_freq,
        x = group_task,
        y = "Frequency",
        title = graph_title,
        x_label = group_task,
        y_label = "Frequency",
        group = task,
        color_mapping = color_mapping,
        group_order = labels,
    )

    active_filters = OrderedDict({task: labels[:-1]})
    active_infos = OrderedDict({group_task: get_all_labels(group_task)})
    filtered_df = data_rct_freq[data_rct_freq[task].isin(labels[:-1])]
    ids = filtered_df["Study_ID"].explode().dropna().unique().tolist()
    return view_layout(title, graph, key, active_filters, active_infos, ids=ids)


def efficacy_safety_view() -> html.Div:
    """Renders the view displaying study counts measuring efficacy and safety endpoints per substance.

    Returns:
        A Dash html.Div component with efficacy/safety endpoint visualizations.
    """
    title = (
        "Effectiveness and safety: Is there enough studies measuring "
        "efficacy and safety endpoints per substance?"
    )
    task = "Study Purpose"
    key = "efficacy-safety-view"
    labels = ["Efficacy endpoints", "Safety endpoints"]
    group_task = "Substances"
    graph_title = "Number of studies measuring efficacy and safety endpoints per substance"

    data_freq = get_freq_grouped(task, group_task, labels=labels, aggregate=True)
    graph = bar_chart(
        data = data_freq,
        x = group_task,
        y = "Frequency",
        title = graph_title,
        x_label = group_task,
        y_label = "Frequency",
        group = task,
        color_mapping = get_color_mapping(task, labels),
        group_order = labels,
    )

    active_filters = OrderedDict({task: labels})
    active_infos = OrderedDict({group_task: get_all_labels(group_task)})
    data_filtered = data_freq[data_freq[task].isin(labels[:-1])]
    ids = data_filtered["Study_ID"].explode().dropna().unique().tolist()

    return view_layout(title, graph, key, active_filters, active_infos, ids)


def longitudinal_view() -> html.Div:
    """Renders the view comparing study counts across longitudinal vs cross-sectional data types per substance.

    Returns:
        A Dash html.Div component displaying study design distribution.
    """
    title = "Do we have enough longitudinal studies and cross-sectional studies for each substance?"
    task = "Data Type"
    key = "longitudinal-view"
    labels = ["Longitudinal short", "Longitudinal long", "Cross-sectional"]
    group_task = "Substances"
    graph_title = "Number of studies per substance for different data types"

    data_freq = get_freq_grouped(task, group_task, labels=labels, aggregate=True)

    graph = bar_chart(
        data = data_freq,
        x = group_task,
        y = "Frequency",
        title = graph_title,
        x_label = group_task,
        y_label = "Frequency",
        group = task,
        color_mapping = get_color_mapping(task, labels),
        group_order = labels,
    )

    filtered_df = data_freq[data_freq[task].isin(labels)]
    ids = filtered_df["Study_ID"].explode().dropna().unique().tolist()
    active_filters = OrderedDict({task: labels})
    active_infos = OrderedDict({group_task: get_all_labels(group_task)})

    return view_layout(
        title,
        graph,
        key,
        active_filters=active_filters,
        active_infos=active_infos,
        ids=ids,
    )


def sex_bias_view() -> html.Div:
    """Renders the view inspecting participant sex distribution across studies per substance.

    Returns:
        A Dash html.Div component displaying participant sex breakdowns.
    """
    title = "Is there sex bias per substance?"
    task = "Sex of Participants"
    key = "sex-bias-view"
    labels = ["Male", "Female", "Both sexes", "Unknown"]
    group_task = "Substances"
    graph_title = "Sex of participants of studies per substance"

    data_freq = get_freq_grouped(task, group_task, labels=labels, aggregate=True)
    graph = bar_chart(
        data = data_freq,
        x = group_task,
        y = "Frequency",
        title = graph_title,
        x_label = group_task,
        y_label = "Frequency",
        group = task,
        color_mapping = get_color_mapping(task, labels),
        group_order = labels,
    )

    active_filters = OrderedDict({task: labels})
    active_infos = OrderedDict({group_task: get_all_labels(group_task)})
    filtered_df = data_freq[data_freq[task].isin(labels)]
    ids = filtered_df["Study_ID"].explode().dropna().unique().tolist()

    return view_layout(
        title,
        graph,
        key,
        active_filters=active_filters,
        active_infos=active_infos,
        ids=ids,
    )


def nr_part_view() -> html.Div:
    """Renders the view analyzing distribution of total participant counts per study by substance.

    Returns:
        A Dash html.Div component showcasing sample size distributions per study.
    """
    title = "Study Participation: How many participants are included per study?"
    task = "Number of Participants"
    group_task = "Substances"
    labels = get_all_labels(task)
    print(f"Labels for {task}: {labels}")
    graph_title = "Number of Participants per Substance"
    key = "nr-part-view"

    data_freq = get_freq_grouped(task, group_task, labels=labels, aggregate=True)

    graph = bar_chart(
        data = data_freq,
        x = group_task,
        y = "Frequency",
        title = graph_title,
        x_label = group_task,
        y_label = "Frequency",
        group = task,
        color_mapping = get_color_mapping(task, labels),
        group_order = labels,
    )

    filtered_df = data_freq[data_freq[task].isin(labels)]
    ids = filtered_df["Study_ID"].explode().dropna().unique().tolist()

    return view_layout(
        title,
        graph,
        key,
        active_filters=OrderedDict({task: labels}),
        active_infos=OrderedDict({group_task: get_all_labels(group_task)}),
        ids=ids,
    )


def study_protocol_view() -> html.Div:
    """Renders a simple summary view displaying all published study protocols.

    Returns:
        A Dash html.Div component showing total protocol counts and study items.
    """
    title = "How many study protocols are available?"
    task = "Study Type"
    label = "Study protocol"
    key = "study-protocol-view"
    filters = OrderedDict({task: [label]})

    ids = get_ids(task, label)
    freq_span = html.P(
        f"Total number of study protocols: {len(ids)}", className="mb-4", id="study-protocol-count"
    )

    return html.Div([
        html.H1(f"{title}", className="my-4"),
        freq_span,
        studies_display(page_key=key, ids=ids, filters=filters, tags=False, protocol_toggle_enabled=False),
    ])


def dosages_view() -> html.Div:
    """Renders the view displaying dosage distributions across substances using box plots.

    Returns:
        A Dash html.Div component containing dosage normalization box plots and controls.
    """
    title = "Inspecting dosage: How are different substances dosed?"
    graph, ids = build_dosage_graph(include_study_protocols=True)

    # Substances actually shown in the study grid's tags column for these studies.
    substances = (
        sorted(get_predictions_by_ids("Substances", ids)["label"].unique().tolist())
        if ids else []
    )

    return html.Div([
        html.H1(f"{title}", className="my-0"),
        html.Div(graph, id="dosage-graph-container"),
        dbc.Row([
            dbc.Col(
                dbc.Button(
                    "Reset selection",
                    id="dosage-reset-btn",
                    color="secondary",
                    className="mb-3",
                ),
                width="auto",
            ),
        ]),
        studies_display(
            page_key="dosage-normalization-page",
            grid_id="dosage-study-grid",
            is_dosage=True,
            tags=True,
            ids=ids,
            infos=OrderedDict({"Substances": substances}),
            show_filters=False,
        ),
    ])
