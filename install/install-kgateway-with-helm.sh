
#!/bin/sh

export KGATEWAY_VERSION="v2.2.1"
export KGATEWAY_HELM_VALUES_FILE="kgateway-helm-values.yaml"
export K8S_GW_API_VERSION="v1.4.0"

#----------------------------------------- Install Gloo Gateway with K8S Gateway API support -----------------------------------------

printf "\nApply K8S Gateway CRDs ....\n"
# kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/$K8S_GW_API_VERSION/standard-install.yaml
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/$K8S_GW_API_VERSION/experimental-install.yaml

# helm upgrade --install gloo glooe/gloo-ee --namespace gloo-system --create-namespace --set-string license_key=$GLOO_GATEWAY_LICENSE_KEY -f $GLOO_GATEWAY_HELM_VALUES_FILE --version $GLOO_GATEWAY_VERSION

printf "\nInstall KGateway CRDs ....\n"
helm upgrade --install kgateway-crds oci://cr.kgateway.dev/kgateway-dev/charts/kgateway-crds \
    --version $KGATEWAY_VERSION \
    --namespace kgateway-system \
    --create-namespace

printf "\nInstall KGateway ...\n"
helm upgrade --install kgateway oci://cr.kgateway.dev/kgateway-dev/charts/kgateway \
    --version $KGATEWAY_VERSION \
    --namespace kgateway-system \
    --create-namespace \
    -f $KGATEWAY_HELM_VALUES_FILE