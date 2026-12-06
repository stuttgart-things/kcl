# Golden test of the role profiles in templates/minio-bucket.yaml
# (claim-machinery-api#154): the values claim-machinery-api enforces for a
# caller with the unlock role order-bucket and for a developer. Run with
# `kcl test ./...` from the module directory.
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

_DEV_NAME = r"^dev-[a-z0-9-]{0,45}[a-z0-9]$"
_DEV_PATH = r"^clusters/(labul/proxmox/machinery-labul|labda/vsphere/machinery)-orders-xrs/dev-[a-z0-9-]+\.yaml$"

_DEV_LIMITS = {
    name = {pattern = _DEV_NAME}
    management_cluster = {enum = ["machinery-labul", "machinery"], default = "machinery-labul"}
    provider_config = {enum = ["minio"], default = "minio"}
    deletion_policy = {enum = ["DeleteIfEmpty"], default = "DeleteIfEmpty"}
    user = {hidden = True}
    access_name = {hidden = True}
    secret_namespace = {hidden = True}
    region = {hidden = True}
    source_path = {pattern = _DEV_PATH}
    order_id = {pattern = r"^ord-[0-9a-f]{12}$"}
}

# Who may order at all: the platform team, developers, and the unlock role.
test_order_roles = lambda {
    assert _tmpl.spec.orderRoles == ["backstage-platform", "backstage-developer", "order-bucket"]
}

# Exactly two profiles: order-bucket first (unchanged), then developers. The
# platform team matches none and keeps the full template; no catch-all.
test_profile_roles = lambda {
    assert len(_profiles) == 2, "profiles: ${[p.roles for p in _profiles]}"
    assert _profiles[0].roles == ["order-bucket"]
    assert _profiles[1].roles == ["backstage-developer"]
}

# The platform team is in no profile and there is no catch-all: it orders
# from the full template, unchanged.
test_platform_unprofiled = lambda {
    _hit = [p.roles for p in _profiles if "backstage-platform" in p.roles or "*" in p.roles]
    assert not _hit, "a profile covers the platform team: ${_hit}"
}

_check_values = lambda got, want {
    _extra = [k for k in got if k not in want]
    _missing = [k for k in want if k not in got]
    _diff = ["${k}: ${got[k]} != ${v}" for k, v in want if k in got and got[k] != v]
    ["extra: ${_extra}" for _ in [1] if _extra] + ["missing: ${_missing}" for _ in [1] if _missing] + _diff
}

test_profile_values = lambda {
    _diff = _check_values(_profiles[0].parameters, _LIMITS)
    assert not _diff, "order-bucket: ${_diff}"
}

test_developer_profile_values = lambda {
    _diff = _check_values(_profiles[1].parameters, _DEV_LIMITS)
    assert not _diff, "backstage-developer: ${_diff}"
}

# Only narrows: every profile parameter exists, every enum value and default
# is one the template allows (its enum, and enumWhen for the profile's
# cluster), and hidden parameters have a template default.
test_profile_narrows = lambda {
    _bad = ["${pr.roles[0]}: ${k}=${v}" for pr in _profiles for k, l in pr.parameters for v in (l.enum or []) + ([l.default] if l.default else []) if _params[k].enum and v not in _params[k].enum]
    assert not _bad, "values outside the template: ${_bad}"
    _unknown = ["${pr.roles[0]}: ${k}" for pr in _profiles for k in pr.parameters if k not in _params]
    assert not _unknown, "not template parameters: ${_unknown}"
    # a cluster without an enumWhen entry allows every provider_config
    _when = ["${pr.roles[0]}: ${c}" for pr in _profiles for c in pr.parameters.management_cluster.enum if c in _params.provider_config.enumWhen.management_cluster and pr.parameters.provider_config.enum[0] not in _params.provider_config.enumWhen.management_cluster[c]]
    assert not _when, "provider_config not allowed on the profile's cluster: ${_when}"
    _nodefault = ["${pr.roles[0]}: ${k}" for pr in _profiles for k, l in pr.parameters if l.hidden and _params[k].default in [None, Undefined]]
    assert not _nodefault, "hidden without a template default: ${_nodefault}"
    # the template's own name pattern still applies on top
    assert regex.match("kargo-verify-abc", _params.name.pattern)
    assert regex.match("dev-abc", _params.name.pattern)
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

# What the order service sends for a developer passes; a name without dev-
# (claim-machinery-api: 400, the profile pattern), another cluster's path, or
# a name longer than the template allows does not.
test_developer_patterns = lambda {
    assert regex.match("dev-a", _DEV_NAME)
    assert regex.match("dev-my-bucket-1", _DEV_NAME)
    _max = "dev-" + "a" * 46
    assert len(_max) == 50 and regex.match(_max, _DEV_NAME) and regex.match(_max, _params.name.pattern)
    assert not regex.match("dev-" + "a" * 47, _DEV_NAME), "51 characters"
    assert not regex.match("my-bucket", _DEV_NAME)
    assert not regex.match("tofu-state", _DEV_NAME)
    assert not regex.match("kargo-verify-abc", _DEV_NAME)
    assert not regex.match("dev-", _DEV_NAME)
    assert not regex.match("dev-abc-", _DEV_NAME)
    assert not regex.match("x-dev-abc", _DEV_NAME)
    assert not regex.match("dev-ABC", _DEV_NAME)
    assert regex.match("clusters/labul/proxmox/machinery-labul-orders-xrs/dev-abc.yaml", _DEV_PATH)
    assert regex.match("clusters/labda/vsphere/machinery-orders-xrs/dev-abc.yaml", _DEV_PATH)
    assert not regex.match("clusters/labul/proxmox/machinery-dev-orders-xrs/dev-abc.yaml", _DEV_PATH)
    assert not regex.match("clusters/labul/proxmox/machinery-orders-xrs/dev-abc.yaml", _DEV_PATH)
    assert not regex.match("clusters/labda/vsphere/machinery-labul-orders-xrs/dev-abc.yaml", _DEV_PATH)
    assert not regex.match("clusters/labul/proxmox/machinery-labul-orders-xrs/abc.yaml", _DEV_PATH)
    assert not regex.match("clusters/labda/vsphere/machinery-orders-xrs/abc.yaml", _DEV_PATH)
    assert not regex.match("clusters/labda/vsphere/machinery-orders-xrs/sub/dev-abc.yaml", _DEV_PATH)
    assert not regex.match("clusters/labul/proxmox/machinery-labul-orders-xrs/sub/dev-abc.yaml", _DEV_PATH)
}
