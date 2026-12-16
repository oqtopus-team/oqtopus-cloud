# Job State Transition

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

The `cancelled` to `succeeded` transition requires the same Provider status update to include an existing retained `{job_id}/result.zip` in `output_files`.
