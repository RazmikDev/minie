"""Audit the new fixture providers independently of selection or generation."""
from pathlib import Path
import runpy


def check(path):
    plugin = runpy.run_path(str(path))
    invoke = plugin["invoke"]
    specs = {op["id"]: op for op in plugin["TOOL"]["operations"]}
    reads = changes = controls = 0
    cases = plugin["CASES"]
    assert len(set(c[0] for c in cases)) == len(cases) == 16
    for name, question, calls, expected in cases:
        state, produced = {}, {}
        changed = False
        if not calls:
            assert expected is None
            controls += 1
            continue
        for index, (op, args) in enumerate(calls):
            spec = specs[op]
            assert set(args) == {s["name"] for s in spec["inputs"]}, name
            for slot in spec["inputs"]:
                value = args[slot["name"]]
                if "needs" in slot:
                    assert produced[slot["needs"]] == value, name
                else:
                    assert value in slot["values"] and value.casefold() in question.casefold(), name
            if "check" in spec:
                assert not changed and index == len(calls) - 2
                changed = True
                read, params = calls[index + 1]
                assert spec["check"] == {"read": read, "equals": expected}
                assert params.items() <= args.items()
                assert invoke(read, params, state) != expected, name
            before = state.copy()
            result = invoke(op, args, state)
            assert type(result) is str and (state != before) == ("check" in spec), name
            if "produces" in spec:
                produced[spec["produces"]] = result
        assert result == expected, name
        changes += int(changed)
        reads += int(not changed)
    assert (reads, changes, controls) == (8, 4, 4)
    print(f"{path.name} passed with {reads} reads, {changes} verified changes and {controls} control cases")


if __name__ == "__main__":
    for module in ("extension_a.py", "extension_b.py"):
        check(Path(__file__).with_name(module))
