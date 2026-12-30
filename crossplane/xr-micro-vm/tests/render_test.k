# Run with `kcl test ./...` from the module directory.
import file
import regex
import runtime
import yaml
import render

_tmpl = yaml.decode(file.read("templates/micro-vm.yaml"))
_mod = file.read("kcl.mod")

_refused = lambda p: {str:} -> bool {
    _err = runtime.catch(lambda {
        render.render(p)
    })
    typeof(_err) == "str" and _err != ""
}

test_defaults = lambda {
    _got = render.render({name = "image-build", requested_by = "user:default/mcfly"})
    assert len(_got) == 1
    assert _got[0].kind == "MicroVM"
    assert _got[0].metadata.name == "image-build"
    assert _got[0].spec == {
        size = "S"
        allowedHosts = []
        owner = "user:default/mcfly"
        clusterName = "kata-labul"
        runtimeClassName = "kata"
        environmentConfig = "labul"
    }, yaml.encode(_got[0].spec)
}

test_order_metadata = lambda {
    _m = render.render({name = "image-build", order_id = "ord-0123456789ab", requested_by = "user:default/mcfly", owner = "user:default/doc"})[0]
    assert _m.metadata.labels["stuttgart-things.com/order-id"] == "ord-0123456789ab"
    assert _m.metadata.annotations["stuttgart-things.com/requested-by"] == "user:default/mcfly"
    assert _m.metadata.annotations["stuttgart-things.com/source-path"] == "clusters/labul/proxmox/machinery-labul-orders-xrs/image-build-microvm.yaml"
    assert _m.spec.owner == "user:default/doc"
}

# The runtime class is not settled: any name goes through.
test_platform_values = lambda {
    _s = render.render({name = "vm1", size = "M", runtime_class = "kata-clh", cluster = "kata-test", environment_config = "harvester"})[0].spec
    assert _s.size == "M"
    assert _s.runtimeClassName == "kata-clh"
    assert _s.clusterName == "kata-test"
    assert _s.environmentConfig == "harvester"
}

# A change of allowed_hosts touches that one field.
test_change_of_hosts = lambda {
    _before = render.render({name = "vm1"})[0]
    _after = render.render({name = "vm1", allowed_hosts = "mirror.gcr.io, ghcr.io"})[0]
    assert _after.spec.allowedHosts == ["mirror.gcr.io", "ghcr.io"]
    assert _before.metadata == _after.metadata
    assert {k = v for k, v in _before.spec if k != "allowedHosts"} == {k = v for k, v in _after.spec if k != "allowedHosts"}
}

test_refuses_hosts = lambda {
    assert all h in ["https://ghcr.io", "*.gcr.io", "ghcr.io:443", "10.0.0.1", "localhost", "GHCR.io", "ghcr.io,ghcr.io", "a b.io"] {
        _refused({name = "vm1", allowed_hosts = h})
    }
    assert not _refused({name = "vm1", allowed_hosts = ",".join(["h${i}.example.com" for i in range(20)])})
    assert _refused({name = "vm1", allowed_hosts = ",".join(["h${i}.example.com" for i in range(21)])})
}

test_refuses_values = lambda {
    assert all n in ["ab", "Build", "my_vm", "1vm", "vm-", "a" * 41] {
        _refused({name = n})
    }
    assert not _refused({name = "a" * 40})
    assert _refused({name = "vm1", size = "L"})
    assert _refused({name = "vm1", management_cluster = "machinery-dev"})
    assert _refused({name = "vm1", runtime_class = "Kata_QEMU"})
    assert _refused({name = "vm1", owner = "group:default/hill-valley"})
    assert _refused({name = "vm1", owner = "mcfly"})
    assert _refused({name = "vm1", order_id = "ord-0123456789ab"})
}

_param = lambda n: str -> {str:} {
    [p for p in _tmpl.spec.parameters if p.name == n][0]
}

# The form offers exactly what the module accepts.
test_template_matches_module = lambda {
    assert _param("size").enum == render.SIZES
    assert [p.name for p in _tmpl.spec.parameters if p?.changeable] == ["allowed_hosts"]
    assert all h in ["", "ghcr.io", "mirror.gcr.io,ghcr.io"] {
        regex.match(h, _param("allowed_hosts").pattern)
    }
    assert all h in ["https://ghcr.io", "*.gcr.io", "10.0.0.1", "ghcr.io,"] {
        not regex.match(h, _param("allowed_hosts").pattern)
    }
    assert 'version = "${_tmpl.spec.tag}"' in _mod
}

# M needs more disk than kata-labul has. The template says so, so that it
# holds for admins as well; another cluster keeps both sizes.
test_size_on_kata_labul = lambda {
    assert _param("size").enumWhen == {cluster = {"kata-labul" = ["S"]}}
    assert _param("cluster").default == "kata-labul"
    assert _param("size").default == "S"
}
