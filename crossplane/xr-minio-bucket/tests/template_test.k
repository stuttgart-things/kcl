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
