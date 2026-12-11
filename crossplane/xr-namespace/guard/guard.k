"""
Names an order may not take (0.4.0).

The Composition (crossplane-configurations k8s/namespace) OWNS the
Namespace: an existing Namespace of that name is taken over, and deleting
the XR -- every teardown -- deletes the Namespace with all its contents.
Since developers may order (orderRoles), names that belong to the cluster
itself are refused here, for every caller: system namespaces, Rancher's
project/user/fleet namespaces, Harvester's and Longhorn's.

Other teams' namespaces are NOT refused -- this module cannot know them.
That stays the reviewer's job in the order's pull request.
"""

RESERVED: [str] = [
    "default"
    "local"
    "kube-system"
    "kube-public"
    "kube-node-lease"
    "flux-system"
    "crossplane-system"
    "cert-manager"
    "argocd"
    "kargo"
    "vault"
    "tekton-pipelines"
    "monitoring"
]

RESERVED_PREFIXES: [str] = [
    "kube-"
    "cattle-"
    "fleet-"
    "rancher-"
    "harvester-"
    "longhorn-"
    "cluster-fleet-"
    # Rancher: c-<cluster>, p-<project>, u-<user>, user-<id> namespaces
    "c-"
    "p-"
    "u-"
    "user-"
]

RESERVED_SUFFIXES: [str] = ["-system"]

reserved = lambda name: str -> bool {
    name in RESERVED or any p in RESERVED_PREFIXES {
        name.startswith(p)
    } or any s in RESERVED_SUFFIXES {
        name.endswith(s)
    }
}
