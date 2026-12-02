# Cómo está armado: cluster, nodos x86, provider Wake-on-LAN y runners

Guía del entorno que corre los jobs `burst-arm64` y `burst-amd64` de este repo. Reproduce cada paso.
Las IPs, MACs, dominios y llaves están reemplazados por placeholders (`<...>`). Las labels usan `burst.example.com/`; usa tu propio dominio.

```
   GitHub Actions (job "burst-amd64")
          │  long-poll (HTTPS saliente, sin puertos abiertos)
          ▼
┌───────────────────────────── Mac Studio M1 (siempre encendido) ─────────────────────────────┐
│ VM Lima (arm64, red bridged) ── k3s server                                                  │
│   arc-systems:  ARC controller + listeners  ──crea──▶  pod runner (arc-runners)              │
│   kube-system:  Cluster Autoscaler ──gRPC mTLS──▶ wol-provider                               │
└─────────────────────────────────────────────────────────────────┬───────────────────────────┘
                     magic packet WoL (broadcast LAN) │  ssh "sudo poweroff"
                                                     ▼
                     PCs x86 (Ryzen, Ubuntu, k3s agent) — apagados hasta que hay trabajo
```

| Pieza | Versión |
|---|---|
| k3s | v1.37.2+k3s1 |
| Cluster Autoscaler | v1.37.0 (`--cloud-provider=externalgrpc`) |
| [oldsj/cluster-autoscaler-wol-provider](https://github.com/oldsj/cluster-autoscaler-wol-provider) | 0.3.1 |
| Actions Runner Controller (runner scale sets) | 0.15.1 |
| actions-runner | 2.338.2 |
| Ubuntu en los x86 y en la VM | 26.04 |

---

## 1. Control plane: VM Lima en el Mac

El control plane va en el Mac, que nunca se apaga. El autoscaler y el provider tienen que vivir en una máquina que **no** se puede apagar.

`burst.yaml` para Lima:

```yaml
base: template:ubuntu-26.04
vmType: vz              # Virtualization.framework (rápido en Apple Silicon)
cpus: 4
memory: 8GiB
disk: 40GiB
mounts: []
networks:
  - lima: bridged       # la VM tiene IP propia en la LAN: necesario para el broadcast WoL
portForwards:
  - guestPortRange: [1, 65535]
    proto: any
    ignore: true
```

```bash
limactl create --name burst burst.yaml && limactl start burst
```

k3s server (`/etc/rancher/k3s/config.yaml` dentro de la VM):

```yaml
node-ip: <IP_VM>
advertise-address: <IP_VM>
flannel-iface: lima0               # la interfaz bridged
tls-san: [<IP_VM>]
disable: [traefik, servicelb]
write-kubeconfig-mode: "0600"
node-label:
  - burst.example.com/role=core    # aquí se fijan CA, provider y ARC
```

```bash
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=v1.37.2+k3s1 sh -
sudo cat /var/lib/rancher/k3s/server/node-token     # para unir los x86
```

## 2. Nodos x86

### 2.1 Sistema y Wake-on-LAN

- Ubuntu 26.04 server, instalado por PXE con autoinstall (cualquier instalación sirve).
- **WoL en la BIOS:** en los Lenovo ThinkCentre, `Wake on LAN = Primary`.
- **WoL en Linux:** Ubuntu deja la NIC en `Wake-on: d` (desactivado). Hay que hacerlo persistente con netplan:

  ```bash
  NIC=$(ip -o route get 1.1.1.1 | sed -n 's/.* dev \([^ ]*\).*/\1/p')
  printf 'network:\n  version: 2\n  ethernets:\n    %s:\n      wakeonlan: true\n' "$NIC" | sudo tee /etc/netplan/90-wol.yaml
  sudo chmod 600 /etc/netplan/90-wol.yaml && sudo netplan apply
  sudo ethtool "$NIC" | grep Wake-on        # debe decir: Wake-on: g
  ```

- **Orden de arranque:** con WoL, estos Lenovo usan la secuencia *Primary*, que traía la red primero. Cada arranque esperaba al PXE y tardaba **4 min 35 s** en vez de ~35 s. Se corrige desde Linux con `think-lmi`, sin entrar a la BIOS:

  ```bash
  D=/sys/class/firmware-attributes/thinklmi/attributes
  sudo cat "$D/PrimaryBootSequence/current_value"     # en algunos modelos: "$D/Primary Boot Sequence/..."
  echo "M.2 Drive 1:Network 1:USB HDD:USB CDROM" | sudo tee "$D/PrimaryBootSequence/current_value"
  # aplica en el próximo arranque
  ```

### 2.2 Unir al cluster + usuario para el apagado

Cada PC es su propio **node group** (`min 0 / max 1`) y se identifica con la label `pool`. El **taint** impide que cualquier pod despierte un PC: solo lo hacen los que piden amd64 y toleran el taint.

`join.sh` (se ejecuta en el x86 con `sudo bash join.sh <pool> <ip>`):

```bash
set -e
POOL="$1"; IP="$2"
# Usuario que usa el provider para apagar: SOLO puede ejecutar poweroff
id autoscaler >/dev/null 2>&1 || useradd -m -s /bin/bash autoscaler
install -d -m 700 -o autoscaler -g autoscaler /home/autoscaler/.ssh
echo '<LLAVE_PUBLICA_ED25519_DEL_PROVIDER>' > /home/autoscaler/.ssh/authorized_keys
chown autoscaler:autoscaler /home/autoscaler/.ssh/authorized_keys; chmod 600 /home/autoscaler/.ssh/authorized_keys
echo 'autoscaler ALL=(root) NOPASSWD: /usr/sbin/poweroff, /usr/bin/systemctl poweroff' > /etc/sudoers.d/91-autoscaler
chmod 440 /etc/sudoers.d/91-autoscaler; visudo -cq

mkdir -p /etc/rancher/k3s
cat > /etc/rancher/k3s/config.yaml <<CFG
server: https://<IP_VM>:6443
token: <NODE_TOKEN>
node-ip: $IP
node-label:
  - burst.example.com/pool=$POOL
node-taint:
  - burst.example.com/x86=true:NoSchedule
CFG
chmod 600 /etc/rancher/k3s/config.yaml
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=v1.37.2+k3s1 INSTALL_K3S_EXEC=agent sh -
```

> Pásalo con `scp` y ejecútalo allá. Mandado como heredoc por `ssh`, el instalador de k3s falló con "hostname contains invalid characters".

En este setup hay tres pools: `x86-32g` (Ryzen 5 PRO 4650GE, 12 hilos), `x86-24g` (ídem) y `x86-16g` (Ryzen 3 PRO 2200GE, 4 hilos).

Al apagarse, el provider borra el objeto Node. Al encenderse, k3s lo vuelve a registrar solo: **no hay que hacer nada en el nodo**.

## 3. El provider Wake-on-LAN

Cluster Autoscaler no sabe encender PCs. Con `--cloud-provider=externalgrpc` le pregunta a un servicio externo "qué grupos de nodos hay" y le pide "sube este grupo a 1" o "borra este nodo". Ese servicio es **oldsj/cluster-autoscaler-wol-provider**:

- **Subir a 1:** manda el magic packet y espera a que el nodo quede `Ready`. Lo reenvía cada 20 s.
- **Bajar a 0:** cuando el CA ya drenó el nodo, entra por SSH, ejecuta `sudo -n /usr/sbin/poweroff`, espera a que deje de responder y borra el Node.
- **Si el apagado falla,** devuelve el nodo sano: le quita el taint de borrado.

### 3.1 Llaves y certificados

```bash
# Llave SSH del provider (la pública va en join.sh)
ssh-keygen -t ed25519 -N '' -C autoscaler -f autoscaler_ed25519

# known_hosts con TODAS las llaves de host de cada x86
for ip in <IP_X86_1> <IP_X86_2> <IP_X86_3>; do ssh-keyscan -T5 $ip; done | sort > known_hosts
```

> ⚠️ Con solo la llave ed25519 de cada host, el cliente SSH de Go negocia otro algoritmo y falla con `knownhosts: key mismatch`. Hay que incluir las tres (ed25519, rsa y ecdsa).

El provider exige **mTLS**: solo el Cluster Autoscaler, con su certificado de cliente, puede pedirle encender o apagar. Crea una CA propia, un certificado de servidor para `wol-provider.kube-system.svc` (con `extendedKeyUsage = serverAuth`) y uno de cliente (`clientAuth`) firmados por esa CA. Luego crea los Secrets:

```bash
kubectl -n kube-system create secret generic wol-provider-tls \
  --from-file=tls.crt=server.crt --from-file=tls.key=server.key --from-file=ca.crt=ca.crt
kubectl -n kube-system create secret generic cluster-autoscaler-tls \
  --from-file=tls.crt=client.crt --from-file=tls.key=client.key --from-file=ca.crt=ca.crt
kubectl -n kube-system create secret generic wol-provider-ssh \
  --from-file=id_ed25519=autoscaler_ed25519 --from-file=known_hosts=known_hosts
```

### 3.2 Configuración

ConfigMap `wol-provider` (`config.yaml`):

```yaml
assignProviderIDs: false     # k3s ya pone spec.providerID = k3s://<nodo>; se declara por máquina
bootTimeout: 10m             # > --max-node-provision-time del CA
wakeResendInterval: 20s
minOffTime: 1m               # no re-encender algo recién apagado
notReadyGrace: 5m
defaults:
  powerOn:  {wol: {broadcast: "<BROADCAST_LAN>:9"}}
  powerOff:
    ssh:
      user: autoscaler
      keyFile: /etc/wol-provider/ssh/id_ed25519
      knownHostsFile: /etc/wol-provider/ssh/known_hosts
      command: sudo -n /usr/sbin/poweroff
nodeGroups:
  - id: x86-32g
    minSize: 0
    maxSize: 1
    template:                # lo que el CA "imagina" al escalar desde 0
      labels: {kubernetes.io/arch: amd64, burst.example.com/pool: x86-32g}
      taints: [{key: burst.example.com/x86, value: "true", effect: NoSchedule}]
      capacity: {cpu: "12", memory: 29Gi, pods: "110", ephemeral-storage: 150Gi}
    machines:
      - node: ubuntu-01
        providerID: k3s://ubuntu-01
        powerOn:  {wol: {mac: "<MAC_X86_1>"}}
        powerOff: {ssh: {host: <IP_X86_1>}}
        probe:    {tcp: {address: "<IP_X86_1>:22"}}
  # ... un bloque igual por cada PC
```

**La capacidad del template** tiene que ser la *allocatable* real del nodo (`kubectl describe node`), redondeada hacia abajo. Si se declara de más, el CA enciende un PC donde después el pod no cabe.

Del Deployment, lo que no es obvio (el resto sale de `deploy/example.yaml` del repo del provider):

```yaml
spec:
  template:
    spec:
      hostNetwork: true                    # el broadcast WoL tiene que salir a la LAN
      dnsPolicy: ClusterFirstWithHostNet
      nodeSelector: {burst.example.com/role: core}   # nunca en un PC que se puede apagar
      securityContext: {fsGroup: 65532}    # la imagen corre como 65532 y tiene que leer la llave SSH
      volumes:
        - name: ssh
          secret: {secretName: wol-provider-ssh, defaultMode: 0440}
```

El ejemplo del provider trae además una **ValidatingAdmissionPolicy** que limita a su ServiceAccount: solo puede poner su anotación `wol-provider/power-off-requested`, quitar taints y borrar **solo** los nodos que él mismo está apagando. Vale la pena aplicarla.

## 4. Cluster Autoscaler

RBAC: el del chart oficial, renderizado sin instalar el release:

```bash
helm template ca autoscaler/cluster-autoscaler --version 9.61.0 -n kube-system \
  --set fullnameOverride=cluster-autoscaler --set cloudProvider=externalgrpc
# quedarse solo con ServiceAccount / ClusterRole / ClusterRoleBinding / Role / RoleBinding
```

cloud-config:

```yaml
address: wol-provider.kube-system.svc:8086
grpc_timeout: 30s
cert: /etc/cluster-autoscaler/tls/tls.crt
key: /etc/cluster-autoscaler/tls/tls.key
cacert: /etc/cluster-autoscaler/tls/ca.crt
```

Imagen `registry.k8s.io/autoscaling/cluster-autoscaler:v1.37.0`, con la misma minor que k3s. Flags:

| Flag | Por qué |
|---|---|
| `--cloud-provider=externalgrpc` | Delega en el provider WoL |
| `--expander=least-waste` | Entre varios PCs, elige el que deja menos recursos sin usar |
| `--max-node-provision-time=5m` | Si en 5 min el nodo no está `Ready`, lo da por fallido (el arranque real es ~40 s) |
| `--new-pod-scale-up-delay=0s` | Reacciona apenas aparece un pod Pending |
| `--scale-down-unneeded-time=10m` | Apaga un PC tras 10 min sin pods que lo necesiten |
| `--skip-nodes-with-local-storage=false` | Que un `emptyDir` no impida apagar |
| `--ignore-daemonsets-utilization=true` | Los DaemonSets no cuentan como uso |

También va con `nodeSelector role=core` y `priorityClassName: system-cluster-critical`.

**Importante al aplicarlo:** hazlo con los x86 **apagados** y sus objetos Node borrados. El provider arranca asumiendo que una máquina sin Node está apagada.

Prueba de punta a punta:

```bash
kubectl run x86 --image=busybox --restart=Never \
  --overrides='{"spec":{"nodeSelector":{"kubernetes.io/arch":"amd64"},"tolerations":[{"key":"burst.example.com/x86","operator":"Exists","effect":"NoSchedule"}]}}' \
  -- sh -c 'uname -m; sleep 60'
kubectl -n kube-system logs -f deploy/wol-provider
# "powered on machine" ... "node registered and Ready" afterWake=40s
```

## 5. Runners: Actions Runner Controller

### 5.1 Cómo se registra un runner (y por qué no hay que abrir puertos)

ARC con **runner scale sets** funciona así:

1. Cada `helm install` de un scale set registra en GitHub un **runner scale set** con un nombre (`burst-amd64`). Ese nombre es lo que va en `runs-on:` del workflow.
2. Un **listener** (un pod en `arc-systems`, en el Mac) mantiene un *long-poll* HTTPS **saliente** contra GitHub y pregunta "¿hay jobs para mí?". Nada entra desde internet.
3. Cuando llega un job, el listener le pide al controller **1 runner**. El controller crea un `EphemeralRunner` y obtiene de GitHub una configuración **JIT**: un registro de un solo uso.
4. Se crea el **pod runner** con esa config. Si pide amd64, no hay ningún nodo x86 encendido y queda **Pending**. Ahí entra el Cluster Autoscaler, que enciende un PC por WoL.
5. Cuando el PC entra al cluster, el pod arranca, el runner se registra con su config JIT, toma **ese** job, lo ejecuta y termina. El controller borra el pod y GitHub da de baja el runner.
6. Sin pods que lo necesiten, a los 10 min el autoscaler apaga el PC.

Con `minRunners: 0` no queda ningún runner esperando: los PCs pueden estar apagados de verdad.

### 5.2 Autenticación: GitHub App

Crea un GitHub App (Settings → Developer settings → GitHub Apps) con estos permisos de repositorio:

- **Administration: Read & write**: registrar y dar de baja runners.
- **Metadata: Read**.

Instálalo **solo** en este repo y crea el Secret:

```bash
kubectl create ns arc-runners
kubectl -n arc-runners create secret generic github-app \
  --from-literal=github_app_id=<APP_ID> \
  --from-literal=github_app_installation_id=<INSTALLATION_ID> \
  --from-file=github_app_private_key=<app>.private-key.pem
```

### 5.3 Imagen del runner

La oficial `ghcr.io/actions/actions-runner` no trae compilador. Se le agrega la toolchain para no perder un minuto con `apt-get` en cada job:

```dockerfile
FROM ghcr.io/actions/actions-runner:2.338.2
USER root
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends build-essential nasm pkg-config curl xz-utils ca-certificates jq \
 && rm -rf /var/lib/apt/lists/*
USER runner
```

Se construye **nativo** en cada arquitectura: un Job de BuildKit en el Mac para arm64 y otro en un x86 para amd64. Después se arma el índice multi-arch con `crane index append` y se sube a un registry privado (`<REGISTRY>/arc/runner-build:2.338.2`).

> GitHub deja de aceptar versiones viejas del runner a los pocos meses: hay que reconstruir la imagen cuando sale una nueva.

### 5.4 Instalación

```bash
# Controller (en el Mac)
helm install arc oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller \
  --version 0.15.1 -n arc-systems --create-namespace \
  --set nodeSelector."burst\.example\.com/role"=core

# Un scale set por arquitectura
helm install burst-amd64 oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  --version 0.15.1 -n arc-runners -f scaleset-amd64.yaml
helm install burst-arm64 oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  --version 0.15.1 -n arc-runners -f scaleset-arm64.yaml
```

`scaleset-amd64.yaml`:

```yaml
githubConfigUrl: https://github.com/csepulveda/burst-ci
githubConfigSecret: github-app
runnerScaleSetName: burst-amd64          # = runs-on del workflow
minRunners: 0
maxRunners: 2
controllerServiceAccount: {namespace: arc-systems, name: arc-gha-rs-controller}
listenerTemplate:                         # el listener siempre en el Mac
  spec:
    nodeSelector: {burst.example.com/role: core}
    containers: [{name: listener}]
template:
  spec:
    nodeSelector: {kubernetes.io/arch: amd64}
    tolerations: [{key: burst.example.com/x86, operator: Exists, effect: NoSchedule}]
    initContainers:                       # ver 5.5
      - name: esperar-netpol
        image: <REGISTRY>/arc/runner-build:2.338.2
        command: [bash, -c, 'for i in $(seq 90); do curl -sk -m2 -o /dev/null https://10.43.0.1:443 || exit 0; sleep 1; done; exit 1']
    containers:
      - name: runner
        image: <REGISTRY>/arc/runner-build:2.338.2
        command: ["/home/runner/run.sh"]
        resources:
          requests: {cpu: "8", memory: 4Gi}   # solo cabe en los Ryzen de 12 hilos
```

`scaleset-arm64.yaml` es igual, pero con `nodeSelector: {kubernetes.io/arch: arm64, burst.example.com/role: core}`, sin toleration, `maxRunners: 1` y `requests: {cpu: "2", memory: 3Gi}`: la VM tiene 4 vCPU y comparte con el control plane.

**El `requests.cpu: "8"` elige la máquina.** Con 8 CPU solo caben los PCs de 12 hilos. Entre esos, `least-waste` elige el de 24 GB, que es el que menos memoria deja sin usar.

### 5.5 Aislar los runners de la LAN

El repo es público y los runners están en mi casa. Los runners solo pueden hablar con DNS e internet:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: runners-solo-internet, namespace: arc-runners}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress: []
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10]
```

**Detalle que encontré probándolo:** el controlador de NetworkPolicy de k3s (kube-router) aplica las reglas **unos segundos después** de que arranca el pod. En ese lapso, el pod sí llegaba al NAS y al API del cluster. El `initContainer` `esperar-netpol` cierra esa ventana: no deja arrancar el runner hasta que el API del cluster (`10.43.0.1`) deja de responder, o sea, hasta que la política ya está activa.

### 5.6 Reglas del repo

- **Triggers:** el workflow solo corre en `push` a `main` y en `workflow_dispatch`. **Nunca** en `pull_request` ni en `pull_request_target`.
- **Ruleset en `main`:** solo el dueño puede actualizarla.
- **Actions → "Fork pull request workflows":** aprobación requerida para **todos** los contribuyentes externos.

  Esta es la regla que cierra el hueco real. En un PR desde un fork, GitHub ejecuta el workflow **tal como viene en el PR**. Alguien podría agregar `on: pull_request` con `runs-on: burst-amd64`, y sin aprobación correría en un PC de mi casa.
- **`GITHUB_TOKEN`:** solo lectura por defecto.

## 6. Tiempos medidos

| Evento | Tiempo |
|---|---|
| Job encolado → WoL enviado | ~5–10 s |
| WoL → nodo `Ready` | 33–41 s |
| Job encolado → runner tomando el job (PC apagado, imagen en caché) | ~1 min |
| Último job → PC apagado | ~13–15 min |

## 7. Problemas que aparecieron

| Síntoma | Causa | Solución |
|---|---|---|
| El arranque por WoL tardaba 4 min 35 s | La BIOS intentaba PXE primero en la secuencia *Primary* | `think-lmi` (sección 2.1) |
| `knownhosts: key mismatch` al apagar | `known_hosts` solo tenía ed25519 | Incluir las 3 llaves de host |
| El provider no podía leer la llave SSH | Imagen distroless, usuario 65532 | `fsGroup: 65532` + `defaultMode: 0440` |
| El runner llegaba a la LAN en sus primeros segundos | kube-router aplica la NetworkPolicy con retraso | `initContainer` `esperar-netpol` |
| En `--dry-run`, el grupo quedaba en backoff | El "encendido" simulado nunca produce un nodo | Validar en modo real |
