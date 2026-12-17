# 5.2. Chain offering no upgrades (502_chain_boundary)

## Tested steps

1. Install the ServiceTemplates for `1.19.3` and `1.21.3` and wait for each to report
   `valid` — the target exists as a template, only the chain refuses it.
2. Create the ServiceTemplateChain listing `1.19.3` alone, deliberately with no
   `availableUpgrades`.
3. Deploy one MultiClusterService with `cert-manager` on `1.19.3`, pods ready.
4. Ask for `1.21.3` and watch for 120s: the release must stay on `1.19.3`. A refusal is
   the absence of a change, so it needs the whole window; any move is an immediate
   failure. KCM keeps the stored version rather than erroring, so nothing-changed is
   the only observable.
5. Remove the services: MCS, ServiceSet, helm release and workloads all gone.

## Scenario schema

```mermaid
%%{init: {'flowchart': {'padding': 10, 'nodeSpacing': 18, 'rankSpacing': 28, 'subGraphTitleMargin': {'top': 6, 'bottom': 10}}}}%%
flowchart LR
    P1["1) Build environment"]

    subgraph P2["2) Deploy services"]
        subgraph W2[" "]
            direction LR
            subgraph D1["Install ServiceTemplates"]
                direction TB
                T1["cert-manager-1-19-3"] ~~~ T2["cert-manager-1-21-3"]
            end

            subgraph D3["Create ServiceTemplateChain"]
                H1["cert-manager-1-19-3<br/>&nbsp;&nbsp;&nbsp;availableUpgrades: none"]
            end

            subgraph D2["Deploy MultiClusterService"]
                direction TB
                subgraph DM["mcs-502-chain-boundary"]
                    direction TB
                    M1["cert-manager-1-19-3"] ~~~ R1["Refer: ServiceTemplateChain"]
                end
            end

            D1 --> D3 --> D2
        end
    end

    subgraph P3["3) Upgrade services"]
        subgraph U2["Upgrade via ServiceTemplateChain"]
            subgraph UM["mcs-502-chain-boundary"]
                direction LR
                V1["cert-manager-1-19-3"] --> V2["cert-manager-1-21-3<br/>rejected"]
            end
        end
    end

    subgraph P4["4) Clean up"]
        C1["Remove services"] --> C2["Remove k0s cluster"]
    end

    P1 --> P2 --> P3 --> P4

    classDef off fill:#d7dde5,stroke:#7c8a9c,color:#33415a
    classDef purple fill:#ede9fe,stroke:#7c3aed,color:#0b1220
    classDef pink fill:#fce7f3,stroke:#db2777,color:#0b1220
    classDef amber fill:#fef3c7,stroke:#d97706,color:#0b1220
    classDef green fill:#dcfce7,stroke:#16a34a,color:#0b1220
    classDef bare fill:none,stroke:none

    class P1,V2 off
    class D1,D2,D3 purple
    class DM,T1,T2,H1,M1,R1,UM,V1 pink
    class U2 amber
    class C1,C2 green
    class W2 bare
```

Defined in [`502_chain_boundary.yaml`](502_chain_boundary.yaml).
