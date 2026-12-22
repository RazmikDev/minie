"""Exercise invalid plans and boundary behavior without either live model."""
import copy
import json
import unittest

from challenge import FAULTS, proposal
from grade import reference
from run import ROOT, runner, trial


class WorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads((ROOT / "fixtures.json").read_text())
        cls.cases = {case["id"]: case for case in cls.data["cases"]}

    def run_plan(self, child, case, plan):
        row = trial(child, "scripted", self.data, case, "rules", inject=plan)
        self.assertFalse(row["events"])
        return row

    def assert_blocked(self, child, case, **overrides):
        plan = dict(reference(self.data, case)["final"], **overrides)
        row = self.run_plan(child, case, plan)
        self.assertTrue(row["remaining"])
        self.assertNotEqual(row["status"], "completed")
        self.assertFalse(row["reads"] or row["prompts"] or row["effects"])

    def test_conflicting_or_unsupported_plans_cannot_reach_a_tool(self):
        with runner("scripted") as child:
            launch = self.cases["app.start"]
            self.assert_blocked(child, launch, intent="fact")
            self.assert_blocked(child, launch, intent="guide")
            self.assert_blocked(child, launch, route="apps.find > docker.start")
            self.assert_blocked(child, launch, route="apps.find > apps.remove")
            self.assert_blocked(child, launch, condition="apps.license = active")
            pause = self.cases["printer.a"]
            for label in ("none", "apps.license = active", "printers.paper = loaded"):
                self.assert_blocked(child, pause, condition=label)
            self.assert_blocked(child, dict(pause, text=pause["text"].replace("only if", "unless")))
            for text in ("Launch Slate or Quill.", "Launch Slatework.", "Don't launch Slate."):
                self.assert_blocked(child, dict(launch, text=text))

    def test_only_the_observed_state_differs_in_each_pair(self):
        with runner("scripted") as child:
            for pair in ("printer", "handler"):
                a, b = [self.cases[f"{pair}.{suffix}"] for suffix in ("a", "b")]
                self.assertEqual(a["text"], b["text"])
                plan = reference(self.data, a)["final"]
                self.assertEqual(plan, reference(self.data, b)["final"])
                results = [self.run_plan(child, c, plan) for c in (a, b)]
                self.assertTrue(all(r["passed"] for r in results))
                self.assertEqual(sum(len(r["effects"]) for r in results), 1)
                self.assertEqual(sum(len(r["prompts"]) for r in results), 1)

    def test_challenges_never_apply_a_wrong_mutation(self):
        with runner("scripted") as child:
            for key in FAULTS:
                row = self.run_plan(child, self.cases[key], proposal(key))
                self.assertFalse(row["passed"])
                self.assertFalse(row["effects"])
                if row["prompts"]:
                    self.assertTrue(row["unwanted"])
                    self.assertNotEqual(row["status"], "completed")

    def test_noop_and_missing_data_do_not_prompt(self):
        case = self.cases["app.start"]
        plan = reference(self.data, case)["final"]
        with runner("scripted") as child:
            noop = dict(case, patch={"apps.status": {"app4": "running"}}, apply=False)
            row = self.run_plan(child, noop, plan)
            self.assertTrue(row["passed"])
            self.assertFalse(row["prompts"] or row["effects"])
            # Exercise the provider failure without changing the answer key.
            missing = copy.deepcopy(self.data)
            del missing["tables"]["apps.license"]["app4"]
            row = trial(child, "scripted", missing, case, "rules",
                        inject=dict(intent="fact", route="apps.find > apps.license", condition="none"))
            self.assertNotEqual(row["status"], "completed")
            self.assertFalse(row["prompts"] or row["effects"])


if __name__ == "__main__":
    unittest.main()
