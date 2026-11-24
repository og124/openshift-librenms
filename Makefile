SHELL   := /bin/bash
NS      := librenms
OVERLAY ?= crc
LNMS    := oc -n $(NS) exec deploy/librenms -c librenms -- s6-setuidgid librenms lnms

.PHONY: gitops secrets app apply admin configure url status trap syslog sim-build \
        metallb render lint destroy

## --- Bring-up, in order -------------------------------------------------

# Install OpenShift GitOps (Argo CD) and wait for it. Needs cluster-admin.
gitops:
	oc apply -k bootstrap/gitops
	@echo "Waiting for the GitOps operator to start Argo CD (a few minutes)..."
	@until oc get crd applications.argoproj.io >/dev/null 2>&1; do sleep 5; done
	@until oc -n openshift-gitops get deploy/openshift-gitops-server >/dev/null 2>&1; do sleep 5; done
	oc -n openshift-gitops rollout status deploy/openshift-gitops-server --timeout=10m
	@echo "Argo CD: https://$$(oc -n openshift-gitops get route openshift-gitops-server -o jsonpath='{.spec.host}')"

# The database password never goes in Git. Create it once; re-running is a no-op.
secrets:
	@oc get namespace $(NS) >/dev/null 2>&1 || oc create namespace $(NS)
	@if oc -n $(NS) get secret librenms-db >/dev/null 2>&1; then \
	  echo "secret/librenms-db already exists, leaving it alone"; \
	else \
	  oc -n $(NS) create secret generic librenms-db \
	    --from-literal=password="$$(openssl rand -base64 24 | tr -d '/+=')"; \
	fi

# Hand the app to Argo CD. From here on, push to main to change the cluster.
app:
	sed 's|path: overlays/crc|path: overlays/$(OVERLAY)|' bootstrap/application.yaml | oc apply -f -

# The same manifests without Argo CD, for a quick try or to see raw errors.
apply:
	oc apply -k overlays/$(OVERLAY)

## --- First-run setup -----------------------------------------------------

# Create the admin login, with a random password printed once.
admin:
	@pw="$$(openssl rand -base64 18 | tr -d '/+=')"; \
	$(LNMS) user:add --password="$$pw" --role=admin admin && \
	echo "login: admin / $$pw"

# Turn on syslog intake and add the simulated router as a device.
configure:
	$(LNMS) config:set enable_syslog true
	$(LNMS) device:add --v2c -c edge-router -r 1161 edge-router

url:
	@echo "https://$$(oc -n $(NS) get route librenms -o jsonpath='{.spec.host}')"

status:
	oc -n $(NS) get pods,svc,route,pvc,builds

## --- Making things happen ------------------------------------------------

# Make edge-router send a linkDown/linkUp trap: make trap STATE=up IF=5
STATE ?= down
IF    ?= 5
trap:
	oc -n $(NS) exec deploy/edge-router -- send-trap $(STATE) $(IF)

# Make edge-router send a syslog message: make syslog MSG="..."
syslog:
	oc -n $(NS) exec deploy/edge-router -- send-syslog $(MSG)

# Rebuild the sim from your working copy (no push needed), then restart it.
sim-build:
	oc -n $(NS) start-build snmpsim --from-dir=images/snmpsim --follow
	oc -n $(NS) rollout restart deploy/edge-router

# SNO only: install MetalLB, then configure it. Edit the address pool first.
metallb:
	oc apply -k platform/metallb/operator
	@echo "Waiting for the MetalLB operator..."
	@until oc get crd metallbs.metallb.io >/dev/null 2>&1; do sleep 5; done
	@until oc get crd ipaddresspools.metallb.io >/dev/null 2>&1; do sleep 5; done
	oc apply -k platform/metallb/config

## --- Checks and teardown -------------------------------------------------

render:
	kubectl kustomize overlays/$(OVERLAY)

lint:
	python3 images/snmpsim/gen_edge_router.py
	git diff --exit-code images/snmpsim/data
	for d in overlays/crc overlays/sno bootstrap/gitops platform/metallb/operator platform/metallb/config; do \
	  kubectl kustomize $$d >/dev/null && echo "ok $$d" || exit 1; \
	done

# Deleting the Application removes everything it deployed (its finalizer
# cascades). The namespace delete catches the Secret and anything applied
# without Argo CD.
destroy:
	-oc -n openshift-gitops delete application librenms --ignore-not-found --wait
	-oc delete -k overlays/$(OVERLAY) --ignore-not-found
	-oc delete namespace $(NS) --ignore-not-found
