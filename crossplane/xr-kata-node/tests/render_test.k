# Run with `kcl test ./...` from the module directory.
import file
import runtime
import yaml
import render

_tmpl = yaml.decode(file.read("templates/kata-node.yaml"))
_mod = file.read("kcl.mod")

_refused = lambda p: {str:} -> bool {
    _err = runtime.catch(lambda {
        render.render(p)
    })
    typeof(_err) == "str" and _err != ""
}

test_order = lambda {
    _got = render.render({name = "kata-labul-2", order_id = "ord-0123456789ab", requested_by = "user:default/mcfly"})
    assert len(_got) == 1
    _x = _got[0]
    assert _x.kind == "KataNode"
    assert _x.metadata.name == "kata-labul-2"
    assert _x.metadata.labels["stuttgart-things.com/order-id"] == "ord-0123456789ab"
    assert _x.metadata.annotations["stuttgart-things.com/owner"] == "group:default/platform-team"
    assert _x.metadata.annotations["stuttgart-things.com/source-path"] == "clusters/labul/proxmox/machinery-labul-orders-xrs/kata-labul-2-katanode.yaml"
    assert _x.spec.clusterName == "kata-labul"
    assert _x.spec.server == "kata-labul.labul.sva.de"
    assert _x.spec.environmentConfig == "labul"
}

# The pool counts the same amount for every node, and a node without a pinned
# template is rebuilt when the lab gets a new one.
test_every_cluster_is_complete = lambda {
    assert all _, c in render.CLUSTERS {
        c.server and c.environmentConfig and c.vm.cpu and c.vm.memory and c.vm.disk and c.vm.templateVmId and "plb_ignore" in c.vm.tags
    }
}

test_refuses_values = lambda {
    assert all n in ["kata-labul", "node2", "kata-labul-", "Kata-labul-2", "kata-labul-" + "a" * 30] {
        _refused({name = n})
    }
    assert _refused({name = "other-2", cluster = "other"})
    assert _refused({name = "kata-labul-2", management_cluster = "machinery-dev"})
}

_param = lambda n: str -> {str:} {
    [p for p in _tmpl.spec.parameters if p.name == n][0]
}

test_template_matches_module = lambda {
    assert _param("cluster").enum == [k for k, _ in render.CLUSTERS]
    assert _tmpl.spec.orderRoles == ["backstage-platform"]
    assert [p.name for p in _tmpl.spec.parameters if p?.changeable] == []
    assert 'version = "${_tmpl.spec.tag}"' in _mod
}
