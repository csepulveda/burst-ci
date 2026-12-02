# burst-ci

El mismo build de C, en cuatro máquinas a la vez: dos runners de GitHub y dos runners propios
en casa. Uno de ellos es un PC x86 que **está apagado** y se enciende solo cuando llega un job.

| Runner | Máquina |
|---|---|
| `ubuntu-24.04` | GitHub, x64, 4 vCPU |
| `ubuntu-24.04-arm` | GitHub, arm64, 4 vCPU |
| `burst-arm64` | Mac Studio M1 Max: VM Lima con k3s, 4 vCPU |
| `burst-amd64` | Lenovo con Ryzen 5 PRO 4650GE, 12 hilos, **encendido por Wake-on-LAN** |

## Qué compila

[FFmpeg](https://ffmpeg.org) 9.1, C con assembly SIMD escrito a mano para cada arquitectura (SSE/AVX2 en x86, NEON en ARM). Mide cuatro etapas:

1. `configure` + `make ffmpeg checkasm`.
2. `checkasm`: compara cada función en assembly contra su versión en C **en la CPU real**: unos 15 mil tests en x86. Es justo lo que una emulación con QEMU no te garantiza.
3. `fate-acodec`: codecs de audio contra referencias.
4. Encode de 60 s de video 1080p sintético con `mpeg4`.

El job **Comparación** arma una tabla con los tiempos de cada máquina y cuánto esperó cada job por su runner. En `burst-amd64`, esa espera incluye encender el PC.

## Cómo funcionan los runners propios

```
merge a main ──▶ GitHub encola el job "burst-amd64"
                   │
                   ▼
   Actions Runner Controller (k3s en el Mac) crea un pod runner que pide amd64
                   │  no hay ningún nodo x86 encendido → Pending
                   ▼
   Cluster Autoscaler + wol-provider ──▶ magic packet Wake-on-LAN ──▶ el PC arranca (~40 s)
                   │
                   ▼
   el runner toma el job, compila, prueba y termina; el pod se borra
                   │  10 min sin trabajo
                   ▼
   el autoscaler apaga el PC por SSH
```

- [Actions Runner Controller](https://github.com/actions/actions-runner-controller): runner scale sets con `minRunners: 0`, un pod efímero por job.
- [Cluster Autoscaler](https://github.com/kubernetes/autoscaler) con `--cloud-provider=externalgrpc`.
- [oldsj/cluster-autoscaler-wol-provider](https://github.com/oldsj/cluster-autoscaler-wol-provider): enciende con Wake-on-LAN y apaga por SSH.

**Cómo armarlo paso a paso** (cluster, nodos x86, provider Wake-on-LAN, autoscaler y registro de los runners): [docs/SETUP.md](docs/SETUP.md).

## Seguridad

El repo es público y dos runners están en mi casa:

- El workflow **solo** corre en push a `main` o a mano (`workflow_dispatch`). No hay `pull_request` ni `pull_request_target`.
- `main` está protegida por un ruleset y solo el dueño puede actualizarla.
- Los workflows de PRs de forks necesitan aprobación manual, para todos los contribuyentes externos.
- Los runners son pods efímeros, con una NetworkPolicy que solo permite DNS e internet, sin acceso a la LAN.

Si haces fork y quieres usar tus propios runners, cambia `burst-arm64` y `burst-amd64` en `.github/workflows/ci.yml`.

## Correrlo localmente

```bash
ci/build.sh local "Mi máquina"    # Linux con gcc, make y nasm (en x86)
cat results/local.json
```


