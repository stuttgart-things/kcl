# Golden test of the role profile in templates/minio-bucket.yaml
# (claim-machinery-api#154): the values claim-machinery-api enforces for a
# caller with the unlock role order-bucket. Run with `kcl test ./...` from the
# module directory.
#
# The patterns are RE2 in claim-machinery-api; these are plain enough to mean
# the same in KCL's regex.
import file
import regex
import yaml

_tmpl = yaml.decode(file.read("templates/minio-bucket.yaml"))
_params = {p.name = p for p in _tmpl.spec.parameters}
_profiles = _tmpl.spec.profiles

_NAME = r"^kargo-verify-[a-z0-9-]+$"
_PATH = r"^clusters/labul/proxmox/machinery-dev-orders-xrs/kargo-verify-[a-z0-9-]+\.yaml$"

# The exact limits: a changed or added one must be a deliberate change of
# this test too.
_LIMITS = {
    name = {pattern = _NAME}
    management_cluster = {enum = ["machinery-dev"], default = "machinery-dev"}
    provider_config = {enum = ["minio"], default = "minio"}
    deletion_policy = {enum = ["DeleteIfEmpty"], default = "DeleteIfEmpty"}
    user = {hidden = True}
    access_name = {hidden = True}
    secret_namespace = {hidden = True}
    region = {hidden = True}
    source_path = {pattern = _PATH}
    order_id = {pattern = r"^ord-[0-9a-f]{12}$"}
}

# Who may order at all: the platform team, and the unlock role.
test_order_roles = lambda {
    assert _tmpl.spec.orderRoles == ["backstage-platform", "order-bucket"]
}

# Exactly one profile, for order-bucket only: the platform team matches none
# and keeps the full template; no catch-all.
test_profile_roles = lambda {
    assert len(_profiles) == 1, "profiles: ${[p.roles for p in _profiles]}"
    assert _profiles[0].roles == ["order-bucket"]
}

test_profile_values = lambda {
    _got = _profiles[0].parameters
    assert sorted([k for k in _got]) == sorted([k for k in _LIMITS]), "parameters: ${[k for k in _got]}"
    _diff = ["${k}: ${_got[k]} != ${v}" for k, v in _LIMITS if _got[k] != v]
    assert not _diff, "${_diff}"
}

# Only narrows: every profile parameter exists, every enum value and default
# is one the template allows (its enum, and enumWhen for the staging
# cluster), and hidden parameters have a template default.
test_profile_narrows = lambda {
    _lim = _profiles[0].parameters
    _unknown = [k for k in _lim if k not in _params]
    assert not _unknown, "not template parameters: ${_unknown}"
    _bad = ["${k}=${v}" for k, l in _lim for v in (l.enum or []) + ([l.default] if l.default else []) if _params[k].enum and v not in _params[k].enum]
    assert not _bad, "values outside the template: ${_bad}"
    assert _lim.provider_config.enum[0] in _params.provider_config.enumWhen.management_cluster["machinery-dev"]
    _nodefault = [k for k, l in _lim if l.hidden and _params[k].default in [None, Undefined]]
    assert not _nodefault, "hidden without a template default: ${_nodefault}"
    # the template's own name pattern still applies on top
    assert regex.match("kargo-verify-abc", _params.name.pattern)
}

# What the gate sends passes; other names and other clusters' paths do not.
test_profile_patterns = lambda {
    assert regex.match("kargo-verify-0123456789ab", _NAME)
    assert regex.match("kargo-verify-v1-2-3", _NAME)
    assert not regex.match("my-bucket", _NAME)
    assert not regex.match("kargo-verify", _NAME)
    assert not regex.match("x-kargo-verify-1", _NAME)
    assert not regex.match("kargo-verify-ABC", _NAME)
    assert regex.match("clusters/labul/proxmox/machinery-dev-orders-xrs/kargo-verify-abc.yaml", _PATH)
    assert not regex.match("clusters/labul/proxmox/machinery-labul-orders-xrs/kargo-verify-abc.yaml", _PATH)
    assert not regex.match("clusters/labda/vsphere/machinery-orders-xrs/kargo-verify-abc.yaml", _PATH)
    assert not regex.match("clusters/labul/proxmox/machinery-dev-orders-xrs/other.yaml", _PATH)
    assert not regex.match("clusters/labul/proxmox/machinery-dev-orders-xrs/sub/kargo-verify-abc.yaml", _PATH)
    assert not regex.match("clusters/labul/proxmox/machinery-dev-orders-xrs/kargo-verify-abc.yml", _PATH)
}
