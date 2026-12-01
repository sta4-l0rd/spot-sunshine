# Spot Lifecycle & Crash Recovery

## Why `RunInstances` Persistent Spot (`stop`)

1. Single fixed instance type (`g4dn.xlarge`) uses `RunInstances` with `InstanceMarketOptions` rather than legacy `RequestSpotInstances`.
2. `SpotInstanceType=persistent` + `InstanceInterruptionBehavior=stop` preserves the root EBS volume across both manual `gaming pause` and AWS capacity interruptions (`instance-stopped-no-capacity`).
3. `ClientToken` + unique `OperationId` tag are persisted in `state.json` before `RunInstances` is called so ambiguous failures retry idempotently without launching duplicate instances.

## Resume Rules (`gaming start`)

- **Manually stopped (`instance-stopped-by-user`):** CLI calls `ec2 start-instances` and waits for Spot re-evaluation.
- **Interrupted (`instance-stopped-no-capacity`):** Only EC2 can restart the instance when capacity returns; the CLI waits/polls without calling `StartInstances`.
- **AZ Mismatch / Replacement Instance:** If the stored instance ID or AZ mismatches, automation stops safely and refuses to attach/overwrite volumes.

## Destruction Ordering (`gaming destroy`)

Cancelling vs terminating in the wrong order can cause a persistent Spot request to reopen and launch a replacement instance:

1. **Request `active` + Instance `running`:** Cancel Spot request first (`CancelSpotInstanceRequests`), then call `TerminateInstances`, then wait for `terminated`.
2. **Request `disabled` + Instance `stopped`:** Cancel Spot request (`CancelSpotInstanceRequests`); EC2 Spot automatically terminates the stopped instance. Wait for `terminated`.
3. **Request `open` + No instance:** Cancel Spot request and wait until terminal.
4. **Unexpected state or multiple matching resources:** Refuse automated destruction and print resource IDs for manual reconciliation.
5. **Root EBS Volume:** Only after the instance is `terminated` and the tagged root volume is `available`, delete the volume explicitly (`DeleteOnTermination=false`).

