# ジョブの状態遷移

```mermaid
stateDiagram-v2
    [*] --> registered :job registered
    registered --> submitted :job submitted

    submitted --> ready : job readying
    ready --> running : execution started
    running --> cancelling :cancel requested
    running --> succeeded :execution succeeded
    running --> failed :execution failed
    running --> cancelled :execution cancelled
    ready --> failed :preprocessing failed
    cancelling --> succeeded :execution succeeded
    cancelling --> failed :execution failed
    cancelling --> cancelled :execution cancelled
    cancelled --> succeeded :retained result recovered

    succeeded --> [*] :deleted
    failed --> [*] :deleted
    registered --> cancelled :cancel requested
    submitted --> cancelled :cancel requested (cancelled in the cloud PF)
    ready --> cancelled :cancel requested
    cancelled --> [*] :deleted
```

`cancelled` から `succeeded` への遷移には、同じ Provider のステータス更新の `output_files` に、ストレージ上に存在する保持済みの `{job_id}/result.zip` を含める必要があります。
