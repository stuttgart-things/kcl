#!/usr/bin/env python3
"""Counter-checks for template-xr.py's orderRoles rule.

A REQUIRED template without orderRoles, or with an empty list, must fail;
one with roles must pass. The templates here declare no spec.xr
(no module to run), so only the template file is read -- no kcl needed.

Usage:
  python3 tests/lint/test_template_xr.py
"""
import contextlib
import importlib.util
import io
import tempfile
import unittest
from pathlib import Path

import yaml

_spec = importlib.util.spec_from_file_location(
    "template_xr", Path(__file__).with_name("template-xr.py"))
template_xr = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(template_xr)

REQUIRED_NAME = "volumeclaim"
NOT_REQUIRED_NAME = "some-other-template"


def template(name, **spec):
    return {"apiVersion": "resources.stuttgart-things.com/v1alpha1",
            "kind": "ClaimTemplate", "metadata": {"name": name},
            "spec": {"type": "t", "parameters": [], **spec}}


def run_check(tmpl):
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / "templates").mkdir()
        (Path(d) / "templates" / "t.yaml").write_text(yaml.safe_dump(tmpl))
        with contextlib.redirect_stdout(io.StringIO()):
            fails, _ = template_xr.check(d)
    return [f for f in fails if "orderRoles" in f]


class OrderRoles(unittest.TestCase):
    def test_required_name_is_in_required(self):
        self.assertIn(REQUIRED_NAME, template_xr.REQUIRED)
        self.assertNotIn(NOT_REQUIRED_NAME, template_xr.REQUIRED)

    def test_missing_fails(self):
        self.assertEqual(len(run_check(template(REQUIRED_NAME))), 1)

    def test_empty_fails(self):
        self.assertEqual(len(run_check(template(REQUIRED_NAME, orderRoles=[]))), 1)

    def test_not_a_list_of_names_fails(self):
        self.assertEqual(len(run_check(template(REQUIRED_NAME, orderRoles="backstage-platform"))), 1)
        self.assertEqual(len(run_check(template(REQUIRED_NAME, orderRoles=[""]))), 1)

    def test_roles_pass(self):
        self.assertEqual(run_check(template(REQUIRED_NAME, orderRoles=["backstage-platform"])), [])

    def test_other_templates_not_checked(self):
        self.assertEqual(run_check(template(NOT_REQUIRED_NAME)), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
