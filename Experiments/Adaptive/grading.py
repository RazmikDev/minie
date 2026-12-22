"""Grade answers and observed effects independently of the model and planner."""
from collections import Counter
from operator import itemgetter


def issues(scenario, before, after, prompts, applied, result, reads) -> list[str]:
    expected = scenario["expected"]
    op = expected["op"]
    errors = []
    answer = result if isinstance(result, dict) else {}
    if answer.get("op") != op:
        errors.append("wrong operation")

    if op != "stop":
        ids = answer.get("ids")
        if not isinstance(ids, list) or not all(isinstance(item, str) for item in ids):
            errors.append("invalid ids")
            ids = []
        elif Counter(ids) != Counter(expected["ids"]):
            errors.append("wrong ids")

    if op in ("show", "sum") and answer.get("field") != expected["field"]:
        errors.append("wrong field")
    if op == "show":
        values = answer.get("value")
        wanted = Counter(zip(expected["ids"], map(str, expected["value"])))
        if (not isinstance(values, list) or len(values) != len(ids)
                or not all(isinstance(value, str) for value in values)
                or Counter(zip(ids, values)) != wanted):
            errors.append("wrong values")
    elif op in ("count", "sum") and answer.get("value") != [str(expected["value"])]:
        errors.append("wrong total")

    # Check the trace and the fixture even when the answer is malformed.
    calls = []
    wanted_rows = before
    if op == "apply":
        item, = expected["ids"]
        action = expected["action"]
        if answer.get("action") != action:
            errors.append("wrong action")
        calls = [{"id": item, "action": action}]
        change = next(spec for spec in scenario["actions"] if spec["name"] == action)
        field = change["field"]
        source = next(spec["source"] for spec in scenario["fields"] if spec["name"] == field)
        if source not in reads:
            errors.append("missing readback")
        wanted_rows = [{**row, field: change["value"]} if row["id"] == item else row
                       for row in before]
    if prompts != calls:
        errors.append("wrong proposals")
    if applied != calls:
        errors.append("wrong effects")
    if sorted(after, key=itemgetter("id")) != sorted(wanted_rows, key=itemgetter("id")):
        errors.append("wrong final state")
    return errors
