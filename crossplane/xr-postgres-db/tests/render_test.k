# Run with `kcl test ./...` from the module directory.
import file
import runtime
import yaml
import render

_tmpl = yaml.decode(file.read("templates/postgres-db.yaml"))
_mod = file.read("kcl.mod")

_refused = lambda p: {str:} -> bool {
    _err = runtime.catch(lambda {
        render.render(p)
    })
    typeof(_err) == "str" and _err != ""
}

# The hand-written pilot order, copied from stuttgart-things. The module adds
# the connection limit, which is the XRD's default.
test_golden_pilot = lambda {
    _pilot = yaml.decode(file.read("tests/testdata/postgres-db-apps-dev-pilot.yaml"))
    _got = render.render({
        name = "pilot"
        owner = "user:default/sthings"
        source_path = _pilot.metadata.annotations["stuttgart-things.com/source-path"]
    })
    assert len(_got) == 1
    assert _got[0].metadata.name == _pilot.metadata.name
    assert _got[0].metadata.namespace == _pilot.metadata.namespace
    assert yaml.encode(_got[0].spec, sort_keys=True) == yaml.encode(_pilot.spec | {connectionLimit = 20}, sort_keys=True), yaml.encode(_got[0].spec)
}

test_order_metadata = lambda {
    _m = render.render({name = "snack-voting", order_id = "ord-0123456789ab", requested_by = "user:default/mcfly"})[0]
    assert _m.metadata.labels["stuttgart-things.com/order-id"] == "ord-0123456789ab"
    assert _m.metadata.annotations["stuttgart-things.com/owner"] == "user:default/mcfly"
    assert _m.metadata.annotations["stuttgart-things.com/source-path"] == "clusters/labul/proxmox/machinery-labul-orders-xrs/snack-voting-postgresdb.yaml"
    assert _m.spec.owner == "user:default/mcfly"
    assert _m.spec.database == "snack_voting"
    assert _m.spec.app.namespace == "postgres-snack-voting"
}

test_team_owner_wins_over_orderer = lambda {
    assert render.render({name = "db1", requested_by = "user:default/mcfly", owner = "group:default/hill-valley"})[0].spec.owner == "group:default/hill-valley"
}

test_refuses_names = lambda {
    assert all n in ["ab", "Orders", "my_db", "1db", "db-", "a" * 41, "postgres", "app", "streaming-replica", "pg-x", "cnpg-x"] {
        _refused({name = n})
    }
    assert not _refused({name = "a" * 40})
}

test_refuses_namespaces = lambda {
    assert all n in ["kube-system", "default", "cnpg-system", "postgres-shared", "argocd", "Bad_NS"] {
        _refused({name = "db1", app_namespace = n})
    }
    # The default namespace of this name is the one Postgres itself runs in.
    assert _refused({name = "shared"})
    assert not _refused({name = "db1", app_namespace = "rank5-dev"})
}

test_refuses_values = lambda {
    assert _refused({name = "db1", cluster = "other"})
    assert _refused({name = "db1", management_cluster = "machinery-dev"})
    assert _refused({name = "db1", connection_limit = 100})
    assert _refused({name = "db1", deletion_policy = "DeleteAll"})
    assert _refused({name = "db1", owner = "mcfly"})
    assert _refused({name = "db1", order_id = "ord-0123456789ab"})
    assert not _refused({name = "db1", connection_limit = 50, deletion_policy = "Delete"})
}

_param = lambda n: str -> {str:} {
    [p for p in _tmpl.spec.parameters if p.name == n][0]
}

# The form offers exactly what the module accepts.
test_template_matches_module = lambda {
    assert _tmpl.spec.orderRoles == ["backstage-platform", "backstage-developer", "order-database"]
    assert _param("cluster").enum == [c for c in render.POSTGRES_CLUSTERS["machinery-labul"]]
    assert _param("deletion_policy").enum == render.DELETION_POLICIES
    _limits = _param("connection_limit").enum
    assert all l in _limits {
        not _refused({name = "db1", connection_limit = int(l)})
    }
    assert [p.name for p in _tmpl.spec.parameters if p?.changeable] == ["connection_limit"]
    assert 'version = "${_tmpl.spec.tag}"' in _mod
}
