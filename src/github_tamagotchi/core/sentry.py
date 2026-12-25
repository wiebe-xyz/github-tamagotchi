"""Sentry settings."""

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from sentry_sdk._types import DataCollectionUserOptions, KeyValueCollectionBehaviour

_PII_TERMS = ["forwarded", "-ip", "remote-", "via", "-user"]
_DENY_PII: "KeyValueCollectionBehaviour" = {"mode": "denylist", "terms": _PII_TERMS}

# sentry-sdk 3 replaced send_default_pii=False with this and collects more by
# default. These values keep user data, bodies and query data out of events,
# and keep sensitive local variables filtered.
DATA_COLLECTION: "DataCollectionUserOptions" = {
    "user_info": False,
    "http_bodies": [],
    "graphql": {"document": False, "variables": False},
    "gen_ai": {"inputs": False, "outputs": False},
    "mcp": {"inputs": False, "outputs": False},
    "database_query_data": False,
    "queues": False,
    "http_headers": {"request": _DENY_PII},
    "cookies": _DENY_PII,
    "url_query_params": _DENY_PII,
    "stack_frame_variables": {"mode": "denylist"},
}
