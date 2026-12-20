# The ClaimTemplates in templates/: who may order, the usage parts, and the
# tag. Run with `kcl test ./...` from the module directory.
import file
import yaml

_tmpls = [yaml.decode(file.read("templates/namespace-${t}.yaml")) for t in ["minimal", "annotated"]]

# Who may order at all (admins always): the platform team, developers, and
# the unlock role. Names the cluster owns are refused in main.k (guard/).
test_order_roles = lambda {
    assert all t in _tmpls {
        t.spec.orderRoles == ["backstage-platform", "backstage-developer", "order-namespace"]
    }
}

test_no_embedded_profiles = lambda {
    assert all t in _tmpls {
        "profiles" not in t.spec
    }, "spec.profiles belongs in the deploying claim-machinery-api's profile file"
}

# The user part names the namespace and warns about the teardown; the
# Composition, the XR and the takeover are the platform's.
test_usage_parts = lambda {
    assert all t in _tmpls {
        "ManagedNamespace" not in t.spec.usage and "everything in it" in t.spec.usage and "ManagedNamespace XR" in t.spec.platformUsage and "managementPolicies" in t.spec.platformUsage
    }
}

# spec.tag is the module version (tests/lint/module-release.py).
test_tag_matches_kcl_mod = lambda {
    _v = [l for l in file.read("kcl.mod").split("\n") if l.startswith("version = ")][0].split("\"")[1]
    assert all t in _tmpls {
        t.spec.tag == _v
    }
}

# The parameters machinery-order-service sets on every order are declared
# (hidden), or claim-machinery-api refuses them for callers with a role
# profile (machinery-order-service#112). requested_by is bound to the login.
test_service_params_declared = lambda {
    assert all t in _tmpls {
        all n in ["requested_by", "order_id", "management_cluster", "source_path"] {
            len([p for p in t.spec.parameters if p.name == n and p.hidden]) == 1
        }
    }
    assert all t in _tmpls {
        [p.identity for p in t.spec.parameters if p.name == "requested_by"] == ["user"]
    }
}
