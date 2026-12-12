"""Unit tests for policycheck: python -I -B -m unittest -v test_policycheck (run in the init directory)."""
from __future__ import annotations

import json
import unittest

from policycheck import policy_problems, text_problems

ARN = "arn:aws:s3:::b/*"


def stmt(**kw: object) -> dict[str, object]:
    base: dict[str, object] = {"Effect": "Allow", "Principal": "*", "Action": ["s3:GetObject"], "Resource": [ARN]}
    base.update(kw)
    return base


def doc(*s: object) -> dict[str, object]:
    return {"Version": "2012-10-17", "Statement": list(s)}


class Public(unittest.TestCase):
    def check(self, d: object) -> None:
        self.assertTrue(policy_problems(d), json.dumps(d))

    def test_star_string(self) -> None:
        self.check(doc(stmt()))

    def test_aws_star(self) -> None:
        self.check(doc(stmt(Principal={"AWS": "*"})))

    def test_aws_list_star(self) -> None:
        self.check(doc(stmt(Principal={"AWS": ["*"]})))

    def test_aws_list_with_star_among_others(self) -> None:
        self.check(doc(stmt(Principal={"AWS": ["arn:aws:iam::123456789012:root", "*"]})))

    def test_wildcard_arns(self) -> None:
        self.check(doc(stmt(Principal={"AWS": "arn:aws:iam::*:root"})))
        self.check(doc(stmt(Principal={"AWS": "arn:aws:iam::123456789012:user/*"})))
        self.check(doc(stmt(Principal={"AWS": "arn:aws:iam::12345678901?:root"})))

    def test_other_principal_types_with_star(self) -> None:
        self.check(doc(stmt(Principal={"Service": "*"})))
        self.check(doc(stmt(Principal={"CanonicalUser": ["*"]})))

    def test_star_in_list(self) -> None:
        self.check(doc(stmt(Principal=["*"])))

    def test_single_statement_object(self) -> None:
        self.check({"Version": "2012-10-17", "Statement": stmt()})

    def test_not_principal_with_allow(self) -> None:
        s = stmt(NotPrincipal={"AWS": "arn:aws:iam::123456789012:root"})
        del s["Principal"]
        self.check(doc(s))

    def test_not_principal_alongside_principal(self) -> None:
        self.check(doc(stmt(Principal={"AWS": "arn:aws:iam::123456789012:root"}, NotPrincipal={"AWS": "x"})))

    def test_effect_casing_and_spaces(self) -> None:
        for e in ("allow", "ALLOW", "aLLoW", " Allow "):
            self.check(doc(stmt(Effect=e)))

    def test_effect_not_a_string(self) -> None:
        for e in (None, 1, True, ["Allow"], {"Allow": 1}):
            self.check(doc(stmt(Effect=e)))

    def test_effect_unknown(self) -> None:
        self.check(doc(stmt(Effect="Permit")))

    def test_allow_without_principal(self) -> None:
        s = stmt()
        del s["Principal"]
        self.check(doc(s))

    def test_unknown_principal_forms(self) -> None:
        for p in (None, "", [], {}, {"AWS": []}, {"AWS": None}, {"AWS": {"x": "*"}}, 5, {"AWS": ["", "arn:aws:iam::1:root"]}):
            self.check(doc(stmt(Principal=p)))

    def test_one_public_statement_among_private_ones(self) -> None:
        private = stmt(Principal={"AWS": "arn:aws:iam::123456789012:root"})
        self.check(doc(private, stmt(), private))

    def test_malformed_documents(self) -> None:
        for d in (None, [], "x", {}, {"Statement": []}, {"Statement": None}, {"Statement": "x"}, {"Statement": [None]}, {"Statement": ["x"]}):
            self.check(d)

    def test_unparseable_text(self) -> None:
        self.assertTrue(text_problems("not json"))
        self.assertTrue(text_problems(""))


class Private(unittest.TestCase):
    def test_deny_everyone(self) -> None:
        self.assertEqual(policy_problems(doc(stmt(Effect="Deny"))), [])
        self.assertEqual(policy_problems(doc(stmt(Effect="deny", Principal={"AWS": ["*"]}))), [])

    def test_named_principal(self) -> None:
        self.assertEqual(policy_problems(doc(stmt(Principal={"AWS": "arn:aws:iam::123456789012:user/app"}))), [])
        self.assertEqual(policy_problems(doc(stmt(Principal={"AWS": ["arn:aws:iam::123456789012:user/a", "arn:aws:iam::123456789012:user/b"]}))), [])

    def test_single_object_named_principal(self) -> None:
        self.assertEqual(policy_problems({"Statement": stmt(Principal={"AWS": "arn:aws:iam::123456789012:root"})}), [])

    def test_text_form(self) -> None:
        self.assertEqual(text_problems(json.dumps(doc(stmt(Effect="Deny")))), [])


if __name__ == "__main__":
    unittest.main()
