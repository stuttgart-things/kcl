# The two ClaimTemplates of this module: each is one lab, and the lab decides
# the kind. templateName is hidden in the template with exactly its lab as
# enum, so claim-machinery-api refuses another lab from any caller (400),
# admins too; spec.xr names the kind the lab renders (tests/lint/template-xr.py
# renders both in CI). Run with `kcl test ./...` from the module directory.
import file
import yaml

_LAB_TEMPLATES = {
    "native-vm-labul-proxmox" = {lab = "labul-proxmox", kind = "NativeProxmoxVM"}
    "native-vm-labda-vsphere" = {lab = "labda-vsphere", kind = "NativeVsphereVM"}
}

_labTemplate = lambda name: str -> {str:} {
    yaml.decode(file.read("templates/${name}.yaml"))
}

_labParam = lambda t: {str:}, name: str -> {str:} {
    [p for p in t.spec.parameters if p.name == name][0]
}

test_template_name_is_one_lab = lambda {
    _bad = ["${n}: templateName ${_labParam(_labTemplate(n), 'templateName')}" for n, w in _LAB_TEMPLATES if not (_labParam(_labTemplate(n), "templateName").hidden and _labParam(_labTemplate(n), "templateName").default == w.lab and _labParam(_labTemplate(n), "templateName").enum == [w.lab])]
    assert not _bad, "templateName must be hidden, default and only enum value its lab: ${_bad}"
}

test_template_xr = lambda {
    _bad = ["${n}: ${_labTemplate(n).spec.xr}" for n, w in _LAB_TEMPLATES if _labTemplate(n).spec.xr != {apiVersion = "resources.stuttgart-things.com/v1alpha1", kind = w.kind}]
    assert not _bad, "spec.xr: ${_bad}"
}

# no profile may widen or re-open templateName
test_profiles_leave_template_name = lambda {
    _bad = ["${n}: ${pr.roles}" for n in _LAB_TEMPLATES for pr in (_labTemplate(n).spec.profiles or []) if "templateName" in (pr.parameters or {})]
    assert not _bad, "a profile limits templateName: ${_bad}"
}

