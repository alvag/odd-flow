import os


def is_disabled():
    return os.environ.get("PI_CODING_AGENT") == "true" or os.environ.get("ODD_FLOW_DISABLE") == "1"
