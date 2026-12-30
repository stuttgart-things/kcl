# Run with `kcl test ./...` from the module directory.
import file
import runtime
import yaml
import render

_tmpl = yaml.decode(file.read("templates/llm-key.yaml"))
_mod = file.read("kcl.mod")

_refused = lambda p: {str:} -> bool {
    _err = runtime.catch(lambda {
        render.render(p)
    })
    typeof(_err) == "str" and _err != ""
}

test_app_key = lambda {
    _got = render.render({name = "snack-voting", order_id = "ord-0123456789ab", requested_by = "user:default/mcfly"})
    assert len(_got) == 1
    _m = _got[0]
    assert _m.metadata.name == "snack-voting"
    assert _m.metadata.labels["stuttgart-things.com/order-id"] == "ord-0123456789ab"
    assert _m.metadata.annotations["stuttgart-things.com/source-path"] == "clusters/labul/proxmox/machinery-labul-orders-xrs/snack-voting-llmkey.yaml"
    assert _m.metadata.annotations["stuttgart-things.com/owner"] == "user:default/mcfly"
    assert _m.spec == {
        owner = "user:default/mcfly"
        type = "app"
        gateway = {url = "https://llm.platform.sthings-vsphere.labul.sva.de"}
        models = ["chat-quality", "embed-default"]
        maxBudget = 5
        budgetDuration = "30d"
        rpmLimit = 60
        rotation = 0
    }, yaml.encode(_m.spec)
}

test_sandbox_key = lambda {
    _s = render.render({name = "opencode-kit", type = "sandbox", owner = "user:default/mcfly", management_cluster = "machinery-dev"})[0]
    assert _s.spec.type == "sandbox"
    assert _s.spec.models == ["chat-quality", "chat-default"]
    assert _s.spec.maxBudget == 2
    assert _s.metadata.annotations["stuttgart-things.com/source-path"] == "clusters/labul/proxmox/machinery-dev-orders-xrs/opencode-kit-llmkey.yaml"
}

test_team_owner_wins_over_orderer = lambda {
    assert render.render({name = "app1", requested_by = "user:default/mcfly", owner = "group:default/hill-valley"})[0].spec.owner == "group:default/hill-valley"
}

# A rotation changes this one line of the order file and nothing else.
test_rotation_changes_one_field = lambda {
    _a = render.render({name = "app1", owner = "user:default/mcfly"})[0]
    _b = render.render({name = "app1", owner = "user:default/mcfly", rotation = 7})[0]
    assert _b.spec.rotation == 7
    assert _a | {spec.rotation = 7} == _b
}

test_refuses_values = lambda {
    assert all n in ["ab", "Orders", "my_key", "1key", "key-", "a" * 41] {
        _refused({name = n})
    }
    assert not _refused({name = "a" * 40})
    assert all r in ["-1", "1.5", "x", "01", "1000000"] {
        _refused({name = "app1", rotation = r})
    }
    assert _refused({name = "app1", type = "personal"})
    assert _refused({name = "app1", management_cluster = "machinery"})
    assert _refused({name = "app1", owner = "mcfly"})
    assert _refused({name = "app1", order_id = "ord-0123456789ab"})
}

_param = lambda n: str -> {str:} {
    [p for p in _tmpl.spec.parameters if p.name == n][0]
}

# The form offers exactly what the module accepts, and says what a type costs.
test_template_matches_module = lambda {
    assert _param("type").enum == [t for t in render.TYPES]
    assert all t, v in render.TYPES {
        "${t}: " in _param("type").description and "${v.maxBudget} US dollars in 30 days" in _param("type").description and v.budgetDuration == "30d"
    }
    assert [p.name for p in _tmpl.spec.parameters if p?.changeable] == ["rotation"]
    assert 'version = "${_tmpl.spec.tag}"' in _mod
}
