# OpenSandbox on the ASF cluster

OpenSandbox uses the Traefik controller already running in `k3d-asf`. The lifecycle API and sandbox gateway each have a host rule on Traefik’s HTTP `web` entrypoint. The server advertises the gateway hostname from `values.yaml` to clients.

| Hostname | Kubernetes service |
| --- | --- |
| `sandbox-api.rohithkankipati.com` | `opensandbox-server:80` |
| `sandbox.rohithkankipati.com` | `opensandbox-ingress-gateway:80` |

## Render, deploy and verify

Run from the Mac that hosts k3d. ASF maps `127.0.0.1:8080` on that Mac to Traefik on port 80. Local verification uses this address and preserves the requested hostname, so it works before DNS publication. [ASF cluster configuration](../asf-deploy/cluster/k3d.yaml)

```sh
# For a keg-only Homebrew Helm 3 installation
export PATH="$(brew --prefix helm@3)/bin:$PATH"

./setup.sh render traefik
./setup.sh deploy k3d-asf traefik
./setup.sh verify k3d-asf
```

Deploy creates or upgrades Helm release `opensandbox`, then runs verification. The final command repeats verification independently. For an existing release using the earlier TLS configuration, run the same deploy command to update the Ingress. Cloudflare handles public HTTPS for this design.

The script requires Kubernetes 1.22+, Helm 3, kubectl, Git, Bash, OpenSSL, curl and jq. The cluster account needs permission to create namespaces, CRDs and cluster RBAC. The defaults request 2 CPUs and 8 GiB for the server and gateway together, plus the controller and sandbox workloads. Review the pinned chart and image versions when upgrading. [Upstream chart](https://github.com/opensandbox-group/OpenSandbox/tree/release-1.3.0/manifests/charts/opensandbox)

The API key lives in `opensandbox-system/opensandbox-api-key`, under `api-key`. Deploy reuses it on upgrades. Verification creates a five-minute `python:3.12-slim` sandbox with `secureAccess: true`, reads a known response through its gateway endpoint, and deletes the test sandbox. It uses the lifecycle key only with the API and the sandbox-specific token with the gateway.

To check the API route alone from the Mac after deploy:

```sh
curl --noproxy '*' --fail -H 'Host: sandbox-api.rohithkankipati.com' http://127.0.0.1:8080/health
```

## Sandbox network

Deploy applies [sandbox-network.yaml](sandbox-network.yaml) to the `opensandbox` namespace, where sandboxes run. Sandboxes may reach the internet, so package installs such as `npm install` and `pip install` work, and DNS. They can't reach anything internal: the cluster's pods and services, the node and its Docker networks, or the home LAN. Public homelab hostnames are reached through Cloudflare like any other site. Only OpenSandbox's server and gateway can connect to a sandbox.

## Publish through the existing Cloudflare Tunnel

The `homelab-edge` connector and `k3d-asf-server-0` share the Docker network named `homelab-edge`. ASF publishes `asf.rohithkankipati.com` through this connector. The hostname routes are managed in Cloudflare. [Shared tunnel configuration](../homelab-edge/README.md)

1. Configure Cloudflare Access policies for both OpenSandbox hostnames before publishing them. Use the existing ASF owner-only policy pattern for interactive users. For automated clients, grant a scoped Service Auth policy and provide Access credentials on both routes.
2. On the existing `homelab-edge` tunnel, add the two hostnames in the table above as published applications. Set each origin to `http://k3d-asf-server-0:80`, matching ASF. Leave the HTTP Host Header override unset so Traefik receives the public hostname. The shared origin serves both names.
3. Outside the local route, confirm that unauthenticated requests are challenged or denied on both hostnames. With Access credentials, confirm the lifecycle API accepts the OpenSandbox key. Request sandbox endpoints with `secureAccess: true` and send the returned endpoint headers when accessing them. Access credentials used for the gateway should be stripped by the trusted edge before forwarding to sandbox applications.

Publication is separate from Helm deployment. Local verification exercises the host rules and services. Testing Cloudflare DNS, TLS and Access requires requests through the published HTTPS hostnames. [OpenSandbox Secure Access](https://open-sandbox.ai/guides/secure-access) · [Cloudflare Access service tokens](https://developers.cloudflare.com/cloudflare-one/access-controls/service-credentials/service-tokens/)

## Developer Console

For a running OpenSandbox installation, add the upstream browser UI with:

```sh
./setup.sh console k3d-asf traefik
```

Open **[the local console](http://sandbox-console.localhost:8080/login)** on the Mac hosting k3d. Choose **Tenant User** to create and manage sandboxes. To copy the existing lifecycle key for that login on macOS:

```sh
kubectl --context k3d-asf -n opensandbox-system get secret opensandbox-api-key \
  -o jsonpath='{.data.api-key}' | base64 -D | pbcopy
```

For **Platform Admin**, use the dedicated console credential:

```sh
kubectl --context k3d-asf -n opensandbox-system get secret opensandbox-console-auth \
  -o jsonpath='{.data.BFF_ADMIN_TOKEN}' | base64 -D | pbcopy
```

The console command builds the two official images for the cluster’s Linux architecture with the existing Docker engine (OrbStack by default), imports them with k3d, and installs the separate `opensandbox-console` Helm release in `opensandbox-system`. Its backend uses the existing lifecycle Service and maps the API key to a single tenant named `local`. The login token and session-signing secret persist across upgrades. After rotating the lifecycle key, restart the console backend so its init container reloads the tenant configuration. Optional Kubernetes diagnostics require additional RBAC; the default installation grants the console access only through the lifecycle API.

For a fresh stack, the same feature is available through the normal setup command:

```sh
./setup.sh render traefik --with-console
./setup.sh deploy k3d-asf traefik --with-console
./setup.sh verify k3d-asf --with-console
```

To verify just the console, use `./console/verify.sh k3d-asf`. It checks the login page, admin session, and the private API’s sandbox listing. To remove the UI, use `helm --kube-context k3d-asf -n opensandbox-system uninstall opensandbox-console`. This preserves the core release and the separately created login Secret.

### Publish the console

The default hostname is local. For remote access, protect `sandbox-console.rohithkankipati.com` with your owner-only Cloudflare Access policy. Set `publicHost: sandbox-console.rohithkankipati.com` in [console/values.yaml](console/values.yaml), then rerun `./setup.sh console k3d-asf traefik`. This switches the console hostname and enables Secure session cookies. Add that hostname to the existing `homelab-edge` tunnel with origin `http://k3d-asf-server-0:80`, retaining the original Host header. Use the HTTPS login URL for browser sessions in this mode. The console continues to call the lifecycle API inside the cluster.

When upgrading OpenSandbox, keep the console chart’s `appVersion` aligned with the upstream release tag in `setup.sh`. [Upstream Developer Console](https://github.com/opensandbox-group/OpenSandbox/tree/release-1.3.0/console)
