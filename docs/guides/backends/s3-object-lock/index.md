---
title: Object Lock (WORM) on AWS S3 | KubeStash
description: Protect KubeStash backups on AWS S3 from deletion and tampering with S3 Object Lock.
menu:
  docs_{{ .version }}:
    identifier: backend-s3-object-lock
    name: S3 Object Lock (WORM)
    parent: backend
    weight: 35
product_name: kubestash
menu_name: docs_{{ .version }}
section_menu_id: guides
---

# S3 Object Lock (WORM)

This guide shows you how to protect the backups that KubeStash stores in an AWS S3 bucket with [S3 Object Lock](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html), a write-once-read-many (WORM) feature. It explains what Object Lock protects you from, what it does not, and how to recover your data after an attack.

## Overview

When Object Lock is enabled on a bucket in `Compliance` mode, nobody, not even the root user of the AWS account, can delete or overwrite an object version, or shorten its retention, until its retention period has passed. This means that someone who steals the credentials KubeStash uses to write backups cannot destroy the backups that are still within their retention period.

KubeStash does the following with this feature:

- It reads the Object Lock configuration of the bucket and shows it in the `BackupStorage` status.
- With `spec.objectLock.required: true`, it refuses to make the `BackupStorage` `Ready` unless the bucket has Object Lock enabled with a default retention (and, optionally, the mode you expect).

> **Important:** The lock starts when an object is uploaded, and KubeStash does not extend it. A [restic](https://restic.net) repository keeps using old files (for example the repository `config`, the key files and old data packs) for as long as a snapshot needs them. These files leave their lock period while they are still in use. **Object Lock alone therefore does not protect a long-lived repository from someone who holds the backup credentials.** The [hardening step](#harden-the-bucket-recommended) below closes this gap, and we recommend it for every production bucket.

## Choose a Lock Mode

You can run KubeStash on a bucket without Object Lock, or with Object Lock in `Governance` or `Compliance` mode. The table compares them. In all three cases the bucket should be versioned.

| | No Object Lock | `Governance` | `Compliance` |
|---|---|---|---|
| `spec.objectLock` | not set | `mode: Governance` | `mode: Compliance` |
| Who can delete a version before its retention ends | Anyone allowed `s3:DeleteObjectVersion` | Only identities with `s3:BypassGovernanceRetention` | Nobody, not even the root user |
| Can the retention be shortened or removed | There is no retention | Yes, with `s3:BypassGovernanceRetention` | No, it can only be extended |
| Someone holds the backup credential (without the bypass permission) | Can erase every version, backups are lost | Backups are protected | Backups are protected |
| Someone holds an administrator credential or controls the account | Everything can be lost | They can give themselves the bypass permission and delete | Locked versions still cannot be deleted |
| Cost of a mistake, or of junk written by an attacker | You can delete it at any time | An administrator can remove it | You pay for the storage until the retention ends, and the bucket cannot be emptied before that |
| Recommended for | Development and testing | When you must be able to remove data early | Production backups that must survive stolen credentials |

Notes:

- Without `spec.objectLock`, KubeStash behaves as before and only reports the lock settings it finds. With `required: true` it refuses to make the `BackupStorage` `Ready` unless the bucket has Object Lock enabled with a default retention.
- Object Lock protects against deletion. An attacker can still **overwrite** an object, which creates a new version and leaves the old one in place. [Recovery](#recovery) explains how to go back to the old version.
- The steps in this guide were verified with `Compliance` mode. The `Governance` column follows the behavior that AWS documents.

## Before You Begin

- You need a Kubernetes cluster and the `kubectl` command-line tool configured to communicate with it. If you do not already have a cluster, you can create one by using [kind](https://kind.sigs.k8s.io/docs/user/quick-start/).
- Install KubeStash in your cluster following the steps [here](/docs/setup/README.md). Use a KubeStash release that supports `spec.objectLock`. Older releases cannot write to a bucket that has a default retention, because S3 rejects their uploads of snapshot metadata.
- Install the [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) and make sure you have the permissions to create and configure a bucket.
- You should be familiar with the following KubeStash concepts:
  - [BackupStorage](/docs/concepts/crds/backupstorage/index.md)
  - [Repository](/docs/concepts/crds/repository/index.md)
  - [Snapshot](/docs/concepts/crds/snapshot/index.md)

To keep everything isolated, we are going to use a separate namespace called `demo` throughout this tutorial.

```bash
$ kubectl create ns demo
namespace/demo created
```

> **Note:** YAML files used in this tutorial are stored in [docs/guides/backends/s3-object-lock/examples](https://github.com/kubestash/docs/tree/{{< param "info.version" >}}/docs/guides/backends/s3-object-lock/examples) directory of [kubestash/docs](https://github.com/kubestash/docs) repository.

## Prepare the Bucket

Object Lock can only be used on a versioned bucket, and it is easiest to enable it when you create the bucket. This is done once, by the person who administers the bucket.

```bash
$ aws s3api create-bucket --bucket kubestash-worm-demo --region us-east-2 \
    --create-bucket-configuration LocationConstraint=us-east-2 \
    --object-lock-enabled-for-bucket
```

Versioning is enabled automatically with Object Lock. Now set the default retention that S3 applies to every new object:

```bash
$ aws s3api put-object-lock-configuration --bucket kubestash-worm-demo \
    --object-lock-configuration '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":1}}}'
```

- **Mode:** use `COMPLIANCE`. In `GOVERNANCE` mode anyone with the `s3:BypassGovernanceRetention` permission can remove the lock, so a stolen key may be enough to remove the protection. KubeStash adds a warning to the message of the `ObjectLockVerified` condition when it finds a bucket in `Governance` mode.
- **Default retention:** this is the lock period applied to every new object. The minimum is 1 day. A longer period protects recent objects for longer, but it also delays the point at which the space of pruned snapshots is freed.
- For the `us-east-1` region, omit `--create-bucket-configuration`.

## Create the BackupStorage

Create the storage secret as described in the [S3 backend guide](/docs/guides/backends/s3/index.md#create-storage-secret). The credential must be allowed to read, write, list and delete objects in the bucket, and it needs one extra permission: `s3:GetBucketObjectLockConfiguration`. Without it, KubeStash cannot read the lock settings. If `objectLock.required` is `true` this makes the `BackupStorage` not ready, and otherwise KubeStash ignores the failure silently.

```bash
$ echo -n '<your-aws-access-key-id-here>' > AWS_ACCESS_KEY_ID
$ echo -n '<your-aws-secret-access-key-here>' > AWS_SECRET_ACCESS_KEY
$ kubectl create secret generic -n demo s3-secret \
    --from-file=./AWS_ACCESS_KEY_ID \
    --from-file=./AWS_SECRET_ACCESS_KEY
secret/s3-secret created
```

Below is the YAML of the `BackupStorage` that we are going to create. It is a regular S3 `BackupStorage` with one extra section, `spec.objectLock`.

```yaml
apiVersion: storage.kubestash.com/v1alpha1
kind: BackupStorage
metadata:
  name: worm-storage
  namespace: demo
spec:
  storage:
    provider: s3
    s3:
      endpoint: https://s3.us-east-2.amazonaws.com
      bucket: kubestash-worm-demo
      region: us-east-2
      prefix: demo
      secretName: s3-secret
  usagePolicy:
    allowedNamespaces:
      from: All
  default: false
  deletionPolicy: Delete
  objectLock:
    required: true
    mode: Compliance
```

Here,

- `spec.objectLock.required` makes the `BackupStorage` refuse to become `Ready` if the bucket has no Object Lock, or has Object Lock without a default retention.
- `spec.objectLock.mode` is the mode the bucket must use (`Compliance` or `Governance`). If the bucket uses a different mode, the `BackupStorage` is not `Ready`.

You can leave `spec.objectLock` out. KubeStash still detects Object Lock on the bucket and reports it in the status, but it does not require it.

Create the `BackupStorage`:

```bash
$ kubectl apply -f https://github.com/kubestash/docs/raw/{{< param "info.version" >}}/docs/guides/backends/s3-object-lock/examples/backupstorage.yaml
backupstorage.storage.kubestash.com/worm-storage created
```

Verify that KubeStash accepted the bucket:

```bash
$ kubectl get backupstorage -n demo worm-storage -o yaml | sed -n '/^status:/,$p'
status:
  conditions:
  - lastTransitionTime: "2026-12-06T06:09:52Z"
    message: Object Lock is enabled on the bucket with mode "Compliance" and default
      retention 24h0m0s.
    reason: ObjectLockEnabled
    status: "True"
    type: ObjectLockVerified
  - lastTransitionTime: "2026-12-06T06:09:56Z"
    message: Successfully initialized backend.
    reason: BackendInitializationSucceeded
    status: "True"
    type: BackendInitialized
  - lastTransitionTime: "2026-12-06T06:09:59Z"
    message: Backend secret exists.
    reason: BackendSecretAvailable
    status: "True"
    type: BackendSecretFound
  objectLock:
    defaultRetention: 24h0m0s
    enabled: true
    mode: Compliance
  phase: Ready
```

The `ObjectLockVerified` condition can have the following reasons:

| Reason                       | Meaning                                                                                                                                                      |
|------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `ObjectLockEnabled`          | The bucket has Object Lock with a default retention. The condition is `True`.                                                                                |
| `ObjectLockNotEnabled`       | The bucket has no Object Lock, or it has Object Lock but no default retention, so the backed up data is not locked.                                          |
| `ObjectLockModeMismatched`   | The bucket uses a different mode from `spec.objectLock.mode`.                                                                                                |
| `ObjectLockCheckFailed`      | KubeStash could not read the Object Lock configuration, for example because the credential lacks `s3:GetBucketObjectLockConfiguration`.                       |
| `ObjectLockNotSupported`     | The storage provider does not support Object Lock. Currently only the `s3` provider does.                                                                    |

When `spec.objectLock.required` is `true`, any reason other than `ObjectLockEnabled` keeps the `BackupStorage` from becoming `Ready`.

The rest of your configuration (`BackupConfiguration`, `RetentionPolicy`, `RestoreSession`) does not change. Back up and restore as usual. Existing `BackupStorage` objects without `spec.objectLock` keep working after an upgrade.

## Harden the Bucket (Recommended)

Without the two settings below, someone with your backup credential can permanently delete every object whose lock has already expired. The settings are applied to the bucket, not to KubeStash.

### Keep Deleted Data for N Days

S3 counts the time of a "noncurrent" version from the moment it was deleted or overwritten, not from its upload. A lifecycle rule on noncurrent versions therefore keeps everything that was deleted or overwritten for `N` days, and still frees the space afterwards.

```json
{
  "Rules": [
    {
      "ID": "keep-deleted-versions-30-days",
      "Status": "Enabled",
      "Filter": {},
      "NoncurrentVersionExpiration": { "NoncurrentDays": 30 },
      "Expiration": { "ExpiredObjectDeleteMarker": true },
      "AbortIncompleteMultipartUpload": { "DaysAfterInitiation": 7 }
    }
  ]
}
```

```bash
$ aws s3api put-bucket-lifecycle-configuration --bucket kubestash-worm-demo \
    --lifecycle-configuration file://lifecycle.json
```

`N` is your **recovery window**. Everything in the [Recovery](#recovery) section depends on you noticing and recovering before `N` days have passed. Choose a value longer than the time you realistically need to detect an attack. We suggest 7 to 30 days.

### Deny Version Deletion to the Backup Credential

Add a bucket policy that stops the backup user from deleting object versions and from changing the rules above:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyVersionDeleteAndPolicyChanges",
      "Effect": "Deny",
      "Principal": { "AWS": "arn:aws:iam::<account-id>:user/<backup-user>" },
      "Action": [
        "s3:DeleteObjectVersion",
        "s3:PutLifecycleConfiguration",
        "s3:PutBucketPolicy",
        "s3:DeleteBucketPolicy",
        "s3:PutBucketVersioning",
        "s3:PutBucketObjectLockConfiguration"
      ],
      "Resource": [
        "arn:aws:s3:::kubestash-worm-demo",
        "arn:aws:s3:::kubestash-worm-demo/*"
      ]
    }
  ]
}
```

```bash
$ aws s3api put-bucket-policy --bucket kubestash-worm-demo --policy file://bucket-policy.json
```

Please note the following:

- KubeStash and restic only need a plain delete, which adds a delete marker. Backups, retention pruning and restores work with this policy in place.
- Create the lifecycle rule **before** you add the policy. Afterwards the backup user cannot change it, and the admin identity has to do it.
- Keep `s3:DeleteBucketPolicy` in the list. It is a separate permission from `s3:PutBucketPolicy`. Without it, a stolen key could delete the whole policy, this deny included.
- Use a **separate admin identity** for recovery. It must not be named in the deny, and it needs `s3:ListBucketVersions`, `s3:GetObjectVersion`, `s3:PutObject`, `s3:DeleteObject` and `s3:DeleteObjectVersion`. Keep its credentials away from the cluster.
- Even better than a deny alone: give the backup user an IAM policy that never grants `s3:DeleteObjectVersion`, `s3:PutObjectRetention` or the bucket-configuration actions, and keep this deny as a second line of defense.

## What the Protection Covers

With both settings in place, the following attacks were run with the backup credential acting as the attacker:

| Attacker action                                                          | Result                                                                          |
|--------------------------------------------------------------------------|---------------------------------------------------------------------------------|
| Delete every version permanently                                         | Refused for every object, including objects whose lock had expired.             |
| Plain delete of the whole prefix                                         | Allowed, but it only adds delete markers. The data is hidden, not destroyed.     |
| Remove its own delete markers                                            | Refused.                                                                        |
| Overwrite objects (data packs, index, `config`, keys, KubeStash metadata) | Allowed, because it is a normal write. The original versions stay behind.       |
| Change the lifecycle rule or the bucket policy, or suspend versioning     | Refused.                                                                        |
| Shorten the lock of an object (Compliance mode)                          | S3 does not allow it.                                                           |

KubeStash makes this kind of damage visible. After data packs were overwritten, the next backup failed in its retention step with a restic error, and the `Repository` showed `INTEGRITY: false`. Alert on a failed `BackupSession` and on `Repository` objects with `integrity: false`.

## What It Does Not Protect Against

- **Someone with administrator rights on the bucket or the account** can remove the deny policy. Compliance mode still prevents the deletion of objects that are younger than their retention period, and nothing more.
- **Not noticing for more than `N` days.** After that, your lifecycle rule purges the old versions.
- **An attack that fills the bucket with large objects.** They are locked for the retention period and cannot be removed before then. They cost money, but they do not destroy your data.
- **A hidden or overwritten prefix does not look broken at first.** The `BackupStorage` of a prefix whose objects are hidden by delete markers can stay `Ready`, with an empty size and no `Repository`. If you recreate such a `BackupStorage` while `metadata.yaml` is hidden, KubeStash writes a new empty `metadata.yaml` over the real one. The real one survives as an older version, but do not recreate the `BackupStorage` during an incident until the data is visible again.
- **Other storage providers.** Only AWS S3 was tested. MinIO, Ceph, GCS, Azure and Oracle were not.
- **A `WipeOut` deletion policy on a Compliance bucket** was not tested. Locked objects cannot be wiped before their retention ends.

## Recovery

Use the admin identity from the previous section for every command below. Write down the time you believe the attack started. If you are not sure, use an earlier time.

### Delete Markers Were Added

If the attacker deleted objects with a plain delete, remove only the delete markers created during the attack. For each delete marker whose `LastModified` is at or after the attack time:

```bash
$ aws s3api delete-objects --bucket kubestash-worm-demo \
    --delete '{"Objects":[{"Key":"<key>","VersionId":"<delete-marker-version-id>"}]}'
```

Afterwards `aws s3 ls` shows the objects again and restores work.

### Objects Were Overwritten

There is no single required way to recover. What matters is the end state: for every key under the affected prefix, the **current version must be the one that was current at a time `T` just before the attack**. Any tool or script that produces that state works, so you can write your own with the AWS CLI or an SDK. The rule per key is:

- if the key existed at `T` and its current version is different, copy the version that was current at `T` forward as the new current version;
- if the key did not exist at `T`, hide it with a plain delete (this adds a delete marker and removes nothing).

As one example, we provide a small bash script, [rollback.sh](https://github.com/kubestash/docs/raw/{{< param "info.version" >}}/docs/guides/backends/s3-object-lock/examples/rollback.sh), that implements this rule. It is a starting point, not a supported tool. Read it and adapt it to your environment before you use it. `<bucket>`, `<region>` and `<prefix>` are the values from your `BackupStorage` (`spec.storage.s3`), and `<T>` is the time just before the attack, for example `2026-12-07T05:51:52Z`. Its dry-run mode prints a summary only:

```bash
$ DRY=1 ./rollback.sh <bucket> <region> <prefix> <T>
keys: 3843  already as at T: 0  hidden at T: 3755  to copy back: 88  to hide (did not exist at T): 0
```

If the numbers look right, run it without `DRY=1`:

```bash
$ ./rollback.sh <bucket> <region> <prefix> <T>
copied back: 88 failed: 0   hidden: 0 failed: 0
```

Whatever tool you use, keep the following in mind:

- Files created after `T` are hidden **whoever wrote them**, because a legitimate new file cannot be told apart from one the attacker planted. Backups taken after `T` are lost. Backups up to `T` restore normally.
- Choose `T` earlier rather than later. A restic repository only grows, so going back further costs you backups, but it does not cost correctness.
- The junk versions the attacker wrote stay in the bucket until their lock expires. That is why the recovery adds new versions and delete markers instead of deleting.
- KubeStash keeps some metadata in the bucket outside the repository directories. The file `metadata.yaml` at the root of the `BackupStorage` prefix lists all the repositories of that prefix, so an overwritten `metadata.yaml` blocks the recovery of **every** repository on it. If it was overwritten, roll back that key too. With the example script, use its full name as the prefix:
  ```bash
  $ ./rollback.sh <bucket> <region> <prefix>metadata.yaml <T>   # e.g. prefix demo/ gives demo/metadata.yaml
  ```

### Restore into a New Cluster

KubeStash rebuilds the `Repository` and `Snapshot` objects from the metadata in the bucket (`metadata.yaml`, `<path>/repository.yaml` and `<path>/snapshots/*.yaml`). In the new cluster you need:

1. **The namespace of every repository** on that prefix, created before the `BackupStorage`. KubeStash recreates each `Repository` in its original namespace, and the `BackupStorage` does not become `Ready` if one of the namespaces is missing.
2. **The Restic encryption secret** (`RESTIC_PASSWORD`) of each repository you want to restore, in the original namespace. Keep a copy of this password outside the cluster. Without it the backups cannot be read.
3. **A `BackupStorage`** on the same bucket and prefix, with credentials that can read them.

Then create a `RestoreSession` as usual, pointing `dataSource` at the original namespace and repository. If the `BackupStorage` shows `NotReady` while the damaged data is still in place, for example with an `unmarshal` error caused by an overwritten `metadata.yaml`, fix the data first. KubeStash retries by itself, and once the data is back the `BackupStorage` becomes `Ready` and the `Repository` and `Snapshot` objects reappear without further action.

> **Note:** If you delete a `BackupStorage` in the new cluster, delete its `Snapshot` and `Repository` objects first, and the `BackupStorage` last. If the `BackupStorage` is already gone, the operator cannot finish cleaning up the others, and they stay in the `Terminating` state. With `deletionPolicy: Delete` these objects hold no backed up data, so you can clear their finalizers after checking the policies.

## Cleanup

To remove the objects created in this tutorial:

```bash
$ kubectl delete backupstorage -n demo worm-storage
backupstorage.storage.kubestash.com "worm-storage" deleted
$ kubectl delete secret -n demo s3-secret
secret "s3-secret" deleted
$ kubectl delete ns demo
namespace "demo" deleted
```

The backed up objects in the bucket stay locked until their retention period ends, so you can only remove the bucket content after that.

## Next Steps

- Learn more about the `BackupStorage` fields from [here](/docs/concepts/crds/backupstorage/index.md).
- Learn how to configure the S3 backend from [here](/docs/guides/backends/s3/index.md).
- Learn how to keep and prune snapshots with a [RetentionPolicy](/docs/concepts/crds/retentionpolicy/index.md).
