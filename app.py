import dash
import dash_bootstrap_components as dbc
import os
import sys
import logging

from dash import html, dcc, Output, Input, State

from pages.about import about_layout
from pages.contact import contact_layout
from pages.home import home_layout
from pages.explore.dual_task import dual_task_layout
from pages.explore.search import search_layout
from pages.explore.time import time_layout
from pages.explore.filter import filter_layout
from pages.insights.views import rct_view, efficacy_safety_view, longitudinal_view, sex_bias_view, nr_part_view, study_protocol_view, dosages_view

from components.layout import header_layout, footer_layout, content_layout
from callbacks import register_callbacks
from flask_talisman import Talisman
from seo import register_seo_routes
import logging
logging.basicConfig(level=logging.DEBUG)


# Configure logging
logging.basicConfig(
    level=logging.INFO,  # Change to WARNING or ERROR if too verbose
    format="%(asctime)s - %(levelname)s - %(name)s - %(message)s",
    handlers=[
        logging.StreamHandler(sys.stdout),  # Log to terminal
        logging.FileHandler("app.log", mode="a"),  # Log to file
    ],
)

logging.getLogger("sqlalchemy").setLevel(logging.WARNING)
logging.getLogger("sqlalchemy.engine").setLevel(logging.WARNING)
logging.getLogger("sqlalchemy.engine.Engine").setLevel(logging.WARNING)
logging.getLogger("sqlalchemy.dialects").setLevel(logging.WARNING)
logging.getLogger("sqlalchemy.orm").setLevel(logging.WARNING)

MAINTENANCE_MODE = os.getenv("MAINTENANCE_MODE", "false").lower() == "true"

# Dash App Initialization
app = dash.Dash(__name__, external_stylesheets=[
                dbc.themes.BOOTSTRAP,
                dbc.icons.FONT_AWESOME
            ],
            suppress_callback_exceptions=True,
            title="PsyNamic")

# Google Search Console verification
app.index_string = '''
<!DOCTYPE html>
<html>
    <head>
        {%metas%}
        <title>{%title%}</title>
        {%favicon%}
        {%css%}

        <meta name="google-site-verification" content="YzdRrOWHszrERzuJwChSqTlk8baDKZQT-MaMw-ynQyE" />
    </head>
    <body>
        {%app_entry%}

        <footer>
            {%config%}
            {%scripts%}
            {%renderer%}
        </footer>
    </body>
</html>
'''

server = app.server
register_seo_routes(server)

csp = {
    "default-src": ["'self'"],
    "script-src": ["'self'"] + app.csp_hashes(),
    "style-src": [
        "'self'", 
        "https://cdn.jsdelivr.net",  # Bootstrap CDN
        "https://use.fontawesome.com", # Font Awesome
        "'unsafe-inline'"             # Required for Plotly's internal styling
    ],
    "font-src": [
        "'self'", 
        "data:",
        "https://cdn.jsdelivr.net", 
        "https://use.fontawesome.com"
    ],
    "connect-src": [
        "'self'",
        "https://cdn.jsdelivr.net"],
    "img-src": ["'self'", "data:"],
    "object-src": ["'none'"],
}

Talisman(server, content_security_policy=csp, force_https=False, strict_transport_security=False)
app.logger.setLevel(logging.DEBUG)

app.layout = html.Div([
    header_layout(),
    dcc.Location(id='url', refresh=False),
    html.Div(
        id='page-content',
        className='mx-5 my-2'
    ),
    footer_layout()
])

maintenance_layout = html.Div(
    [
        html.Img(
            src="/assets/automate.png",
            style={
                "width": "250px",
                "marginBottom": "30px"
            }
        ),
        html.H1("PsyNamic is currently down for maintenance"),
        html.P("We are performing updates. Please check back soon."),
    ],
    className="text-center mt-5"
)

@app.callback(dash.Output('page-content', 'children'),
              [dash.Input('url', 'pathname')])
def display_page(pathname: str):
    if MAINTENANCE_MODE:
        return content_layout(maintenance_layout)

    if pathname == '/about':
        return content_layout([about_layout()])
    elif pathname == '/contact':
        return content_layout([contact_layout()])
    elif pathname.startswith('/explore'):
        
        if pathname == '/explore/time':
            return content_layout([time_layout()])
        elif pathname == '/explore/search':
            return content_layout([search_layout()])
        elif pathname == '/explore/dual-task':
            return content_layout(dual_task_layout('Substances', 'Condition'))
        elif pathname == '/explore/filter':
            return content_layout(filter_layout())
        else:
            return content_layout([home_layout()])
    elif pathname.startswith('/insights'):
        if pathname == '/insights/evidence-volume':
            return content_layout([rct_view()])
        elif pathname == '/insights/efficacy-safety':
            return content_layout([efficacy_safety_view()])
        elif pathname == '/insights/long-term':
            return content_layout([longitudinal_view()])
        elif pathname == '/insights/sex-bias':
            return content_layout([sex_bias_view()])
        elif pathname == '/insights/participants':
            return content_layout([nr_part_view()])
        elif pathname == '/insights/study-protocol':
            return content_layout([study_protocol_view()])
        elif pathname == '/insights/dosage':
            return content_layout([dosages_view()])
    else:
        return content_layout([home_layout()])

register_callbacks(app)

if __name__ == '__main__':
    port = int(os.getenv('PORT', 8050))
    app.run_server(debug=True, host='0.0.0.0', port=port)
