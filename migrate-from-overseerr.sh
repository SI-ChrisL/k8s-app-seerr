#!/usr/bin/env bash
#
# Clone the overseerr config volume into the new seerr namespace.
#
# Longhorn / CSI volume cloning (PVC dataSource) only works WITHIN a namespace,
# so a cross-namespace move is done with a tar pipe between two helper pods:
#
#     overseerr/config-overseerr-0  --tar-->  seerr/seerr-pvc
#
# The data is identical (sqlite db + settings.json); seerr runs its in-place
# overseerr->seerr migration on first boot once it mounts the populated volume.
#
# Run this AFTER `kubectl apply` of namespace.yml + pvc.yml and AFTER scaling
# overseerr down, but BEFORE syncing the seerr Deployment.
set -euo pipefail

SRC_NS="overseerr"
SRC_PVC="config-overseerr-0"
DST_NS="seerr"
DST_PVC="seerr-pvc"

echo ">> Scaling down overseerr (releases the RWO volume)..."
kubectl -n "$SRC_NS" scale statefulset/overseerr --replicas=0
kubectl -n "$SRC_NS" rollout status statefulset/overseerr --timeout=120s || true
# Wait for the overseerr pod to fully terminate so the volume detaches.
kubectl -n "$SRC_NS" wait --for=delete pod -l app=overseerr --timeout=120s || true

echo ">> Launching helper pods..."
kubectl -n "$SRC_NS" apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: pvc-migrate-src
spec:
  restartPolicy: Never
  containers:
    - name: c
      image: alpine
      command: ["sleep", "3600"]
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: ${SRC_PVC}
EOF

kubectl -n "$DST_NS" apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: pvc-migrate-dst
spec:
  restartPolicy: Never
  containers:
    - name: c
      image: alpine
      command: ["sleep", "3600"]
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: ${DST_PVC}
EOF

echo ">> Waiting for helper pods to be Ready..."
kubectl -n "$SRC_NS" wait --for=condition=Ready pod/pvc-migrate-src --timeout=180s
kubectl -n "$DST_NS" wait --for=condition=Ready pod/pvc-migrate-dst --timeout=180s

echo ">> Copying ${SRC_NS}/${SRC_PVC} -> ${DST_NS}/${DST_PVC} ..."
kubectl exec -n "$SRC_NS" pvc-migrate-src -- tar -C /data -cf - . \
  | kubectl exec -i -n "$DST_NS" pvc-migrate-dst -- tar -C /data -xf -

echo ">> Ensuring node user (1000:1000) owns the migrated config..."
kubectl exec -n "$DST_NS" pvc-migrate-dst -- chown -R 1000:1000 /data

echo ">> Destination contents:"
kubectl exec -n "$DST_NS" pvc-migrate-dst -- ls -la /data

echo ">> Cleaning up helper pods..."
kubectl delete pod -n "$SRC_NS" pvc-migrate-src --wait=false
kubectl delete pod -n "$DST_NS" pvc-migrate-dst --wait=false

echo ">> Done. Now sync the seerr ArgoCD app to start the Deployment."
