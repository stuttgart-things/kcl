# XR-LLM-KEY

KCL module for **LLM key orders**: the `LLMKey` XR of crossplane-configurations
`llm/llm-key`, as claim-machinery-api renders it for machinery-order-service and
the claims CLI (stuttgart-things/stuttgart-things#5935).

ClaimTemplate: [`templates/llm-key.yaml`](templates/llm-key.yaml),
`orderRoles: [backstage-platform, backstage-developer, order-llm-key]`.

## Parameters

| Parameter | Default | |
|---|---|---|
| `name` | required | app or sandbox, 3-40 characters `a-z 0-9 -` |
| `type` | `app` | `app` or `sandbox`, see below |
| `rotation` | `0` | any other number replaces the key. The only parameter an order may change later |
| `owner` | the orderer | who may read the key in Vault |

`requested_by`, `order_id`, `management_cluster` and `source_path` are set by the
services.

## Types

The orderer picks a type, the platform sets what it gets: `TYPES` in
[`render/render.k`](render/render.k). There is no parameter for budget or models.

| Type | For | Models | Budget | Requests per minute |
|---|---|---|---|---|
| `app` | one app | `chat-quality`, `embed-default` | 5 US dollars in 30 days | 60 |
| `sandbox` | one Docker Sandbox (sbx) | `chat-quality`, `chat-default` | 2 US dollars in 30 days | 60 |

A new value here applies to new orders. A running order keeps what its file says.

## Lifetime

How long a key lives is not set here but by the management cluster:
`spec.lifetime` in machinery-order-service, by `type`
(stuttgart-things/stuttgart-things#6003).

## Changing an order

The change pull request is checked by `hack/claim-change.py` in
stuttgart-things/stuttgart-things, which knows `spec.rotation`. Change both.

## Usage text

Vault path, URL, models and budget come from `.live.info`: the `infoFields` of
`LLMKey` in machinery's watch set (stuttgart-things/flux
`cicd/machinery/watch-config.yaml`).

## Tests

```bash
kcl test ./...
```
