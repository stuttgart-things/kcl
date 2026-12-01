# Golden test of the role profiles in templates/native-vm-labul-proxmox.yaml
# (claim-machinery-api#154): the values claim-machinery-api enforces for a
# non-admin order. Run with `kcl test ./...` from the module directory.
#
# The patterns are RE2 in claim-machinery-api; these are plain enough to mean
# the same in KCL's regex.
import file
import regex
import yaml

_tmpl = yaml.decode(file.read("templates/native-vm-labul-proxmox.yaml"))
_params = {p.name = p for p in _tmpl.spec.parameters}
_profiles = _tmpl.spec.profiles

_profile = lambda role: str -> {str:} {
    [p for p in _profiles if role in p.roles][0]
}

_LIMITS = {
    use_case = {enum = ["baseos", "kind"]}
    size = {enum = ["small", "medium"]}
    environment_config = {enum = ["labul"]}
    source_path = {pattern = r"^clusters/labul/[a-z0-9/-]+-orders-xrs/[a-z0-9-]+\.yaml$"}
    order_id = {pattern = r"^ord-[0-9a-f]{12}$"}
}

# The staging team's profile comes first: its members also have
# backstage-developer, and the first matching profile applies.
test_profile_order = lambda {
    # exactly these three: an added profile (a wider one) must be a
    # deliberate change of this test too; the catch-all last
    assert len(_profiles) == 3, "profiles: ${[p.roles for p in _profiles]}"
    assert _profiles[0].roles == ["backstage-team-ai-personas"]
    assert _profiles[1].roles == ["backstage-developer"]
    assert _profiles[2].roles == ["*"]
}

test_profile_values = lambda {
    _staging = _profile("backstage-team-ai-personas").parameters
    _dev = _profile("backstage-developer").parameters
    _rest = _profiles[2].parameters
    assert _staging.management_cluster.enum == ["machinery-labul", "machinery-dev"]
    assert _dev.management_cluster.enum == ["machinery-labul"]
    assert _rest.management_cluster.enum == ["machinery-labul"]
    _checks = [[_p[k] == v for k, v in _LIMITS] for _p in [_staging, _dev, _rest]]
    assert all c in _checks {all x in c {x}}
}

# Profiles only narrow: every enum value is one the template allows, and the
# template's defaults stay inside the profile (claim-machinery-api refuses a
# profile otherwise).
test_profile_narrows = lambda {
    _bad = ["${pr.roles[0]}: ${name}=${v}" for pr in _profiles for name, lim in pr.parameters for v in (lim.enum or []) if _params[name].enum and v not in _params[name].enum]
    assert not _bad, "enum values outside the template: ${_bad}"
    _defaults = ["${pr.roles[0]}: ${name} default ${_params[name].default}" for pr in _profiles for name, lim in pr.parameters if lim.enum and _params[name].default and _params[name].default not in lim.enum]
    assert not _defaults, "template defaults outside a profile: ${_defaults}"
}

# Who may order at all: the unlock role order-vm is the way in for anybody
# who is not a developer.
test_order_roles = lambda {
    assert _tmpl.spec.orderRoles == ["backstage-platform", "backstage-developer", "backstage-team-ai-personas", "order-vm"]
}

# What the order service sends passes; anything outside an orders directory,
# or a hand-made order ID, does not.
test_profile_patterns = lambda {
    _path = _LIMITS.source_path.pattern
    assert regex.match("clusters/labul/proxmox/machinery-labul-orders-xrs/web1.yaml", _path)
    assert regex.match("clusters/labul/proxmox/machinery-dev-orders-xrs/vm2.yaml", _path)
    assert not regex.match("clusters/labul/proxmox/machinery-labul-xrs/web1.yaml", _path)
    assert not regex.match("clusters/labda/vsphere/machinery-orders-xrs/web1.yaml", _path)
    assert not regex.match("clusters/labul/proxmox/machinery-labul-orders-xrs/sub/web1.yml", _path)
    assert not regex.match("../machinery-labul-orders-xrs/web1.yaml", _path)
    assert not regex.match("clusters/labul/proxmox/machinery-labul-orders-xrs/Web1.yaml", _path)
    _id = _LIMITS.order_id.pattern
    assert regex.match("ord-0123456789ab", _id)
    assert not regex.match("ord-0123456789abc", _id)
    assert not regex.match("anything", _id)
}
