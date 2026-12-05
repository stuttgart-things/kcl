# Named label sets for Argo CD app platforms (decision 6.2, #438).
#
# Every entry is checked against what the ApplicationSets in
# stuttgart-things/argocd platforms/ actually select on — see the note on each.
import schema as s

profileTable: {str:s.Profile} = {
    # platforms/network. Opt-out, so the umbrella turns on cilium-lb,
    # cilium-gateway, cert-manager install/selfsigned/cluster-ca and
    # trust-manager install/bundle. Two components are switched OFF because on a
    # cluster built as a ClusterStack they cannot render:
    #   - cert-manager-vault-pki: the Platform's vaultIssuer owns the Vault issuer
    #     (decision 4), and the AppSet would need its own Vault annotations;
    #   - cilium-gateway-secondary: needs a second clusterbook reservation
    #     (fqdn-secondary), which a ClusterStack does not make.
    network = s.Profile {
        labels = {
            "network-platform" = "true"
            "network-platform/cert-manager-vault-pki" = "false"
            "network-platform/cilium-gateway-secondary" = "false"
        }
    }
    # platforms/security: external-secrets and kyverno. The stores AppSet is an
    # opt-in gate the stack derives from spec.secretStores.
    security = s.Profile {
        labels = {"security-platform" = "true"}
    }
    # platforms/storage with openebs as the StorageClass. Opt-out, so longhorn
    # and both nfs-csi entries are switched off — nfs-csi-storageclasses would
    # additionally wait on an nfs-config gate forever. cloudnative-pg is opt-in
    # and stays out of this profile.
    "storage-openebs" = s.Profile {
        labels = {
            "storage-platform" = "true"
            "storage-platform/longhorn" = "false"
            "storage-platform/nfs-csi-install" = "false"
            "storage-platform/nfs-csi-storageclasses" = "false"
        }
        # What openebs provides, for the platforms that ask for a class.
        annotations = {
            "observability-platform.stuttgart-things.com/storage-class" = "openebs-hostpath"
            "homerun2-platform.stuttgart-things.com/storage-class" = "openebs-hostpath"
            "cicd-platform.stuttgart-things.com/storage-class" = "openebs-hostpath"
        }
    }
    # platforms/storage with Longhorn as the default StorageClass
    # (stuttgart-things/stuttgart-things#3715, sthings-app). openebs is switched
    # OFF, not just left beside it: the longhorn AppSet claims the default class
    # only when `storage-platform/openebs` is "false", so two classes never both
    # claim it. nfs-csi off for storage-openebs's reason.
    #
    # The nodes need iscsid running and iscsi_tcp loaded (ansible
    # sthings.baseos.longhorn_node as a baseos stage), or every PVC stays
    # Pending. Left to the order: the replica count (it depends on the node
    # count; the AppSet defaults to 1) and the UI route (longhorn-ui-route has
    # no login).
    "storage-longhorn" = s.Profile {
        labels = {
            "storage-platform" = "true"
            "storage-platform/openebs" = "false"
            "storage-platform/nfs-csi-install" = "false"
            "storage-platform/nfs-csi-storageclasses" = "false"
        }
        annotations = {
            "storage-platform.stuttgart-things.com/longhorn-default-class" = "true"
            "observability-platform.stuttgart-things.com/storage-class" = "longhorn"
            "homerun2-platform.stuttgart-things.com/storage-class" = "longhorn"
            "cicd-platform.stuttgart-things.com/storage-class" = "longhorn"
        }
    }
    # platforms/observability: kube-prometheus-stack. Its secrets-config gate,
    # secret-store and webhook key are derived by the stack from clusterSecrets
    # and spec.secretStores; alert-webhook-url is environment and stays on the XR.
    observability = s.Profile {
        labels = {"observability-platform" = "true"}
    }
    # platforms/base: reloader.
    base = s.Profile {
        labels = {"base-platform" = "true"}
    }
    # platforms/cicd, KARGO ONLY (stuttgart-things/stuttgart-things#3232). Every
    # AppSet there is opt-out behind the one umbrella `cicd-platform`, so turning
    # it on turns on the whole delivery layer -- crossplane, tekton, machinery
    # and the rest -- unless each is switched off by name. Hence the list: it is
    # every opt-out key platforms/cicd selects on (2026-09-27), all "false"
    # except kargo, which the umbrella leaves on. An AppSet added there later is
    # ON for this profile until it is listed here -- tests/lint/profile-gates.py
    # compares the list with argocd main every day and fails until it is.
    #
    # openebs: storage-openebs already installs it through platforms/storage.
    # The crossplane-ansible/-proxmoxvm/-vspherevm gates are opt-in and stay
    # unset.
    #
    # kargo-admin comes from Vault: the `kargo` AppSecretProfile writes
    # kargo/<cluster>, and the stack derives the store and the
    # cicd-platform.stuttgart-things.com/secrets-config gate that
    # appset-kargo reads (argocd v0.57.0).
    kargo = s.Profile {
        labels = {
            "cicd-platform" = "true"
            "cicd-platform/argo-rollouts" = "false"
            "cicd-platform/crossplane" = "false"
            "cicd-platform/dapr" = "false"
            "cicd-platform/kro" = "false"
            "cicd-platform/machinery" = "false"
            "cicd-platform/openebs" = "false"
            "cicd-platform/tekton" = "false"
        }
        appSecrets = ["kargo"]
    }
    # --- app platforms, with the secrets they read (#464) --------------------
    # platforms/homerun2: redis-stack, omni-pitcher, catchers, scout. Gated on
    # homerun2-platform.stuttgart-things.com/secrets-config, which the stack
    # derives once the AppSecretProfile resolves; the storage class comes from a
    # storage profile.
    # The cicd platform's opt-in components (#3798). Each sets the umbrella and
    # ITS OWN gates to "true" and nothing to "false": profiles merge last-wins,
    # so a "false" here would switch off what another profile in the same
    # order turned on, depending on the order. Which of the umbrella's OPT-OUT
    # components stay off is the ORDER's to say -- create-cluster-stack writes
    # every cicd-platform gate explicitly into spec.rancher.argocd.labels,
    # which wins over every profile. A hand-written order must do the same.
    workflows = s.Profile {
        labels = {
            "cicd-platform" = "true"
            "cicd-platform/dapr" = "true"
            "cicd-platform/kro" = "true"
            "cicd-platform/dapr-workflows" = "true"
            "cicd-platform/template-execution" = "true"
            "cicd-platform/cluster-build-watch" = "true"
        }
        appSecrets = ["dapr-workflows"]
    }
    # harbor and zot are alternatives (one registry per cluster): the form
    # offers them as one choice.
    harbor = s.Profile {
        labels = {
            "cicd-platform" = "true"
            "cicd-platform/harbor" = "true"
        }
        appSecrets = ["harbor"]
    }
    zot = s.Profile {
        labels = {
            "cicd-platform" = "true"
            "cicd-platform/zot" = "true"
        }
        appSecrets = ["zot"]
    }
    # A cluster's OWN Argo CD next to the central one (stuttgart-things#5364):
    # what Kargo's argocd-update needs in the cluster Kargo runs in. The
    # central Argo CD keeps delivering the platform; the local one runs what
    # its root Application points at (argocd cicd/argo-cd, opt-in AppSet).
    # Only switches ON, like the other cicd component profiles. Login is
    # ZITADEL only; the issuer and the root path are order annotations
    # (environment-specific, so not here).
    #
    # appSecrets: argocd-secret's server.secretkey from cicd/<cluster>-argocd,
    # and through it the cicd store + secrets-config gate. The OIDC client is a
    # ZitadelOidcClient's own entry next to it.
    argocd = s.Profile {
        labels = {
            "cicd-platform" = "true"
            "cicd-platform/argocd" = "true"
        }
        appSecrets = ["argocd"]
    }
    homerun2 = s.Profile {
        labels = {"homerun2-platform" = "true"}
        appSecrets = ["homerun2"]
    }
    # platforms/tabletennis: ONE Application that ships schmetterpause, zaehlwerk
    # and the light-catcher (apps/tabletennis/install). So it needs all three
    # declarations, and zaehlwerk's and tabletennis' reads of homerun2's entry
    # make homerun2 a required profile in the same order — xplane-cluster fails
    # the render otherwise.
    #
    # storage-platform/cloudnative-pg: schmetterpause's database is a
    # CloudNativePG Cluster, and the operator is OPT-IN in platforms/storage.
    # Without it the database Application fails on a missing
    # postgresql.cnpg.io/v1 API and the app never starts (rancher-join-test8).
    # Only the component: the umbrella storage-platform comes from a storage
    # profile (storage-openebs), and xplane-cluster refuses an order that turns
    # the component on without one.
    tabletennis = s.Profile {
        labels = {
            "tabletennis-platform" = "true"
            "storage-platform/cloudnative-pg" = "true"
            # ... and the Barman Cloud plugin, which is the second half of that
            # sentence. apps/schmetterpause/database renders an ObjectStore
            # (barmancloud.cnpg.io/v1) as soon as backup OR recovery is set, so
            # without the plugin the database Application fails to sync with
            # "failed to discover server resources for group version
            # barmancloud.cnpg.io/v1" and the app waits forever on a database
            # that is never created. Measured on schmetterpause-rehearsal1,
            # 2026-09-20 (#286) — a rebuild recovers FROM a backup, so for the
            # case this platform exists for the plugin is not optional.
            #
            # Installing it creates no backups; the chart decides that.
            "storage-platform/cloudnative-pg-barman" = "true"
        }
        appSecrets = ["schmetterpause", "zaehlwerk", "tabletennis"]
    }
}
