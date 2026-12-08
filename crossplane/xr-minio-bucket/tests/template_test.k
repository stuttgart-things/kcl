# The ClaimTemplate templates/minio-bucket.yaml: who may order, and no
# embedded role profiles -- those are deployment-specific and belong in the
# deploying claim-machinery-api's profile file (object form template entry),
# not in the module. Run with `kcl test ./...` from the module directory.
import file
import yaml

_tmpl = yaml.decode(file.read("templates/minio-bucket.yaml"))

# Who may order at all: the platform team, developers, and the unlock role.
test_order_roles = lambda {
    assert _tmpl.spec.orderRoles == ["backstage-platform", "backstage-developer", "order-bucket"]
}

test_no_embedded_profiles = lambda {
    assert "profiles" not in _tmpl.spec, "spec.profiles belongs in the deploying claim-machinery-api's profile file"
}

_param = lambda n: str -> {str:} {
    [p for p in _tmpl.spec.parameters if p.name == n][0]
}

# No deployment values in the shared template: which ProviderConfigs and
# management clusters exist is narrowed by the deployment's profile file,
# which can only narrow (enum/pattern) -- so the template offers a free,
# pattern-checked name; its only default is the conventional `minio`
# (the same fallback render.k uses).
test_provider_config_is_generic = lambda {
    _pc = _param("provider_config")
    assert "enum" not in _pc and "enumWhen" not in _pc, "${_pc}"
    assert _pc["default"] == "minio"
    assert _pc.pattern
}

test_management_cluster_has_no_default = lambda {
    assert _param("management_cluster")["default"] == ""
}

# spec.tag is the module version (tests/lint/module-release.py).
test_tag_matches_kcl_mod = lambda {
    assert _tmpl.spec.tag == "0.4.0"
}
