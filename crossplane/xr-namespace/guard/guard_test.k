test_reserved_exact = lambda {
    assert all n in ["default", "kube-system", "flux-system", "crossplane-system", "argocd", "vault", "local"] {
        reserved(n)
    }
}

test_reserved_prefixes_and_suffixes = lambda {
    assert all n in ["kube-foo", "cattle-fleet-system", "cattle-monitoring", "harvester-public", "longhorn-system", "fleet-default", "p-sfgv4", "c-cxgxd", "u-abc12", "user-x9", "metallb-system", "rancher-alerting"] {
        reserved(n)
    }
}

test_team_names_allowed = lambda {
    assert all n in ["demo-ns", "team-alpha", "vms", "apps-dev", "mcfly-test", "cnpg", "systemd-test", "pi"] {
        not reserved(n)
    }
}
