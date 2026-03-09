#!/bin/sh

pushd ..

# Deploy the Gateways

# Gateway
kubectl create namespace ingress-gw --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f gateways/gw-parameters.yaml
kubectl apply -f gateways/gw.yaml

# Label the default namespace, so the gateway will accept the HTTPRoute from that namespace.
printf "\nLabel default namespace ...\n"
kubectl label namespaces default --overwrite shared-gateway-access="true"

# HTTPRoute
printf "\nDeploy HTTPRoute ...\n"
kubectl apply -f routes/redirect-httproute.yaml

popd