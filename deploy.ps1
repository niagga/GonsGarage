# GonsGarage - despliegue remoto (plantilla Arnela).
#
# Dos modos, y el script elige solo segun lo que encuentre en el servidor:
#   - git:   el directorio remoto es un checkout git (tiene .git). Hace git pull --ff-only,
#            despues la guarda y despues el up. No copia nada: el codigo ya esta en el server.
#            Es el modo de `ggarcia@192.168.1.100:/DATA/AppData/gonsgarage`.
#   - copia: el directorio remoto no es un checkout git. Copia el arbol local por scp
#            (backend/, frontend/, etc.) y despues guarda + up. Requiere un usuario con
#            permiso de escritura (root en un VPS). -Copy fuerza este modo.
#
# En esta carpeta del repo, ejecutar antes:  git pull (para el modo copia)
#
# Camino recomendado: scripts/deploy-prod.sh en el servidor (git pull + compose + rollback).
# Este script es la alternativa desde tu PC y aplica las MISMAS guardas de
# aislamiento que scripts/deploy-prod.sh (P0-T1: GonsGarage PROD usa su propio `postgres`).
#
# Uso:
#   .\deploy.ps1 -DryRun                                         # solo guardas + comandos, sin red
#   .\deploy.ps1                                                 # deploy con los valores por defecto
#   .\deploy.ps1 -RemoteUser ggarcia -IdentityFile C:\ruta\key   # host sin root (modo git)
#   .\deploy.ps1 -Server 10.0.0.5 -RemoteUser root -Copy         # forzar copia por scp
#
# Salida: exit 0 si las guardas pasan (y el deploy termina OK), exit 1 si algo se rechaza.
#
# Nota de encoding: este fichero se mantiene en ASCII puro porque Windows PowerShell 5.1
# lee los .ps1 sin BOM como ANSI y los acentos salen corruptos en pantalla.

[CmdletBinding()]
param(
    # Ejecuta las guardas y muestra los comandos que se enviarian al servidor, sin red.
    [switch]$DryRun,

    # Segundo `-f` opcional para `docker compose` (vacio = solo docker-compose.prod.yml).
    # Un valor que acople Arnela se rechaza; ver deploy/README.md.
    [string]$ComposeOverride = "",

    # Host SSH del servidor de produccion.
    [string]$Server = "192.168.1.100",

    # Usuario SSH. Necesita escribir en el directorio remoto (modo copia) o ser dueno del
    # checkout git y estar en el grupo docker (modo git). En `homes` el usuario es ggarcia:
    # root esta denegado y no hay sudo.
    [Alias("User")]
    [string]$RemoteUser = "root",

    # Directorio de deploy en el servidor (contiene docker-compose.prod.yml y .env.prod).
    [string]$RemoteDir = "/DATA/AppData/gonsgarage",

    # Clave privada SSH. Se pasa como `-i` con IdentitiesOnly=yes para que el servidor no
    # tenga que adivinar. Sin este parametro se usa la configuracion normal de ssh.
    [string]$IdentityFile = "",

    # Fuerza el modo copia (scp) aunque el directorio remoto sea un checkout git.
    [switch]$Copy
)

$SERVER = $Server.Trim()
$USER = $RemoteUser.Trim()
$REMOTE_DIR = $RemoteDir.Trim()
$IDENTITY = $IdentityFile.Trim()

# Politica P0-T1: Postgres propio del stack, sin red Arnela. Vacio por defecto.
$COMPOSE_OVERRIDE = $ComposeOverride

$ErrorActionPreference = "Stop"

function Fail {
    param([string]$Message)
    Write-Host ""
    Write-Host $Message -ForegroundColor Red
    Write-Host ""
    exit 1
}

# Lista de ficheros compose y argumentos equivalentes para la shell remota.
$composeFiles = @("docker-compose.prod.yml")
if ($COMPOSE_OVERRIDE.Trim().Length -gt 0) {
    $composeFiles += $COMPOSE_OVERRIDE.Trim()
}
$composeArgs = (($composeFiles | ForEach-Object { "-f $_" }) -join " ")

# Cuerpo de la guarda remota (bash). Se ejecuta en el servidor antes de cada `up` y
# tambien en -DryRun: lo que se prueba aca es exactamente lo que corre alla.
# Equivale a assert_gonsgarage_isolation() de scripts/deploy-prod.sh.
$remoteGuardBody = @'
set -eu

# IMPORTANTE: este bloque viaja como argumento de ssh, no como archivo.
# Windows PowerShell 5.1 borra las comillas dobles de un argumento nativo, y una
# comilla doble sin cerrar deja el script remoto invalido (bash: unexpected EOF).
# Por eso aca NO se usan comillas dobles: solo simples y variables desnudas.
#
# Nombres por defecto de produccion. GONS_ENV_FILE / GONS_COMPOSE_FILE permiten
# apuntar la guarda a otros ficheros en pruebas locales, sin tocar los reales.
ENV_FILE=${GONS_ENV_FILE:-.env.prod}
COMPOSE_FILE=${GONS_COMPOSE_FILE:-docker-compose.prod.yml}
OVERRIDE='__OVERRIDE__'

if [ ! -f $COMPOSE_FILE ]; then
  echo 'Error: no se encuentra' $COMPOSE_FILE 'en' $(pwd) >&2
  exit 1
fi

if [ ! -f $ENV_FILE ]; then
  echo 'Error: falta' $ENV_FILE 'en' $(pwd) '- variables de produccion, no versionar' >&2
  exit 1
fi

case $OVERRIDE in
  '') ;;
  *[Aa][Rr][Nn][Ee][Ll][Aa]*)
    echo 'Error: COMPOSE_OVERRIDE='$OVERRIDE' acopla Arnela. GonsGarage PROD usa Postgres propio (P0-T1).' >&2
    echo '       Dejar el override vacio y apuntar DATABASE_URL al servicio postgres de docker-compose.prod.yml.' >&2
    exit 1
    ;;
  *)
    if [ ! -f $OVERRIDE ]; then
      echo 'Error: COMPOSE_OVERRIDE='$OVERRIDE' no existe en' $(pwd) >&2
      exit 1
    fi
    ;;
esac

if grep -qEi '@arnela-postgres[:/]|//arnela-postgres' $ENV_FILE 2>/dev/null; then
  echo 'Error:' $ENV_FILE 'referencia arnela-postgres. Tras el cutover P0-T1 eso esta prohibido.' >&2
  echo '       Esperado: DATABASE_URL=...@postgres:5432/gonsgarage?... - ver deploy/README.md' >&2
  exit 1
fi

if ! grep -qE '@postgres[:/]|//postgres[:/]' $ENV_FILE 2>/dev/null; then
  echo 'WARN:' $ENV_FILE 'no parece usar host postgres - servicio compose de GonsGarage.' >&2
fi

if ! grep -qE '^[[:space:]]*postgres:' $COMPOSE_FILE 2>/dev/null; then
  echo 'Error:' $COMPOSE_FILE 'no declara el servicio postgres. Sin el, el API queda sin DB.' >&2
  exit 1
fi

echo '==> Guarda de aislamiento OK - compose:' $COMPOSE_FILE 'override:' ${OVERRIDE:-ninguno}
'@

# El repo se normaliza a CRLF en Windows (core.autocrlf) y bash en Linux no tolera
# el \r al final de linea, asi que cualquier script que viaje por ssh se pasa a LF.
function ConvertTo-Lf {
    param([string]$Text)
    return $Text.Replace("`r`n", "`n")
}

function Get-RemoteGuardScript {
    return (ConvertTo-Lf $remoteGuardBody).Replace("__OVERRIDE__", $COMPOSE_OVERRIDE.Trim())
}

# --- Guarda local: el override no puede acoplar Arnela ni faltar en el repo ---
function Assert-LocalIsolation {
    if ($COMPOSE_OVERRIDE.Trim().Length -eq 0) {
        return
    }

    $override = $COMPOSE_OVERRIDE.Trim()

    # La guarda remota embute el override en un literal bash con comillas simples y lo
    # usa sin comillas, y ademas el nombre entra en la linea de `docker compose` sin
    # citar: solo se acepta un charset seguro.
    if ($override -notmatch '^[A-Za-z0-9._/-]+$') {
        Fail "COMPOSE_OVERRIDE=$override contiene caracteres no permitidos. Solo letras, numeros, punto, guion, guion bajo y barra: la guarda remota no puede citar el nombre de forma segura."
    }

    if ($override -match "(?i)arnela") {
        Fail @"
COMPOSE_OVERRIDE=$override acopla Arnela. GonsGarage PROD usa Postgres propio (P0-T1: cutover de red).

  En su lugar:
    1. DATABASE_URL=...@postgres:5432/gonsgarage?sslmode=disable  en .env.prod del servidor
    2. Dejar el override vacio:  .\deploy.ps1 -ComposeOverride ""
    3. Deploy por el camino recomendado: en el servidor, bash scripts/deploy-prod.sh deploy

  docker-compose.prod.arnela-network.yml queda como legado y este script ya no lo copia.
  Contexto del incidente: docs/mvp-next-steps.md#incidente-dns-arnela-postgres
"@
    }

    if (-not (Test-Path (Join-Path $PSScriptRoot $override))) {
        Fail "COMPOSE_OVERRIDE=$override no existe en $PSScriptRoot"
    }
}

# Argumentos comunes de ssh/scp. Se pasan como array (splatting) para que PowerShell no
# tenga que re-citar nada: un path con espacios o comillas se rompe en PS 5.1.
$sshOpts = @()
if ($IDENTITY.Length -gt 0) {
    $sshOpts += @("-i", $IDENTITY, "-o", "IdentitiesOnly=yes")
}

# Falla temprano si se pidio una clave que no existe: mejor que el primer ssh falle con
# un mensaje raro del servidor.
function Assert-LocalIdentity {
    if ($IDENTITY.Length -eq 0) {
        return
    }
    if ($IDENTITY -match '\s') {
        Fail "-IdentityFile=$IDENTITY contiene espacios. PowerShell 5.1 rompe el argumento al pasarlo a ssh: copia la clave a una ruta sin espacios."
    }
    if (-not (Test-Path -LiteralPath $IDENTITY)) {
        Fail "-IdentityFile=$IDENTITY no existe en esta maquina."
    }
}

# Falla si el ultimo proceso nativo (ssh/scp) salio con error. Antes los pasos 1-3 de
# ssh/scp ignoraban $LASTEXITCODE y un fallo de copia terminaba en un up con codigo viejo.
function Assert-NativeLastExit {
    param([string]$What)
    if ($LASTEXITCODE -ne 0) {
        Fail "$What fallo (exit $LASTEXITCODE). Revisar la salida de arriba; rollback: bash scripts/deploy-prod.sh rollback"
    }
}

# El override de red Arnela es legado: no se copia al servidor.
$items = @(
    "docker-compose.prod.yml",
    ".env.prod.example",
    "backend",
    "frontend",
    "nginx"
)

# El override se valida localmente contra el repo, asi que tambien hay que copiarlo:
# sin esto la guarda remota no lo encuentra y aborta cualquier uso de -ComposeOverride.
if ($COMPOSE_OVERRIDE.Trim().Length -gt 0) {
    $items += $COMPOSE_OVERRIDE.Trim()
}

Write-Host "=== GonsGarage deploy ===" -ForegroundColor Cyan
Write-Host ""

Assert-LocalIsolation
Assert-LocalIdentity

# Comando completo que se ejecuta en el servidor, en este orden:
#   1. cd al directorio de deploy: la guarda mira archivos relativos, asi que sin el cd
#      inspecciona el home del usuario de ssh y aborta todo deploy.
#   2. (modo git) git pull --ff-only: el pull puede traer otro compose, y la guarda tiene
#      que mirar el que se va a levantar. Por eso va antes de la guarda y no despues.
#   3. guarda de aislamiento: corta antes de tocar contenedores si algo no cumple.
#   4. rebuild + up.
# Ojo: un here-string de PowerShell NO incluye el salto de linea final, por eso el `n
# explicito: sin el, el cd queda pegado al `set -eu` de la guarda.
$composeTail = ConvertTo-Lf @"

docker compose ${composeArgs} --env-file .env.prod up -d --build
"@

$remoteCommandCopy = "cd ${REMOTE_DIR}`n" + (Get-RemoteGuardScript) + $composeTail
# En modo git el `set -eu` va antes del pull (un pull fallido tiene que abortar el deploy)
# y la guarda se encola sin su propia linea: el mismo `set -eu` cubre pull + guarda + up.
$guardForGit = (Get-RemoteGuardScript) -replace "^set -eu`n", ""
$remoteCommandGit = "cd ${REMOTE_DIR}`n" + (ConvertTo-Lf "set -eu`ngit pull --ff-only origin main`n") + $guardForGit + $composeTail

# Modo de deploy. El probe es una llamada ssh de solo lectura: no crea ni copia nada.
# Si el directorio remoto es un checkout git, el codigo ya vive en el servidor y copiar el
# arbol local solo ensuciaria ese checkout (y ademas exigiria escribir ahi).
function Get-RemoteMode {
    if ($Copy) {
        return "copia"
    }
    $probe = & ssh @sshOpts "${USER}@${SERVER}" "[ -d '${REMOTE_DIR}/.git' ] && echo GONS_GIT || echo GONS_PLAIN" 2>$null
    Assert-NativeLastExit "el probe del modo de deploy"
    if ("$probe" -match "GONS_GIT") {
        return "git"
    }
    return "copia"
}

if ($DryRun) {
    Write-Host "[DryRun] Guarda local OK." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "[DryRun] Modo: se detecta en el servidor ([ -d .git ]). Se muestran los dos comandos." -ForegroundColor Yellow
    Write-Host "[DryRun] Comando si el directorio remoto NO es un checkout git (se copia el arbol local):" -ForegroundColor Yellow
    Write-Host $remoteCommandCopy
    Write-Host ""
    Write-Host "[DryRun] Comando si ES un checkout git (git pull, sin copiar nada):" -ForegroundColor Yellow
    Write-Host $remoteCommandGit
    Write-Host ""
    Write-Host "[DryRun] Nada se copio ni se ejecuto en ${USER}@${SERVER}." -ForegroundColor Yellow
    exit 0
}

$envBootstrap = ConvertTo-Lf @"
cd ${REMOTE_DIR}
if [ ! -f .env.prod ]; then
  cp .env.prod.example .env.prod
  echo '.env.prod creado desde example - editar JWT_SECRET y DATABASE_URL antes del up'
else
  echo '.env.prod ya existe'
fi
"@

$mode = Get-RemoteMode
Write-Host "Modo: $mode (destino ${USER}@${SERVER}:${REMOTE_DIR})" -ForegroundColor Cyan

if ($mode -eq "git") {
    # El codigo ya vive en el servidor: copiar el arbol local solo ensuciaria ese checkout.
    Write-Host "[1/3] .env.prod en el servidor (si no existe)..." -ForegroundColor Yellow
    & ssh @sshOpts "${USER}@${SERVER}" $envBootstrap
    Assert-NativeLastExit "el bootstrap de .env.prod"

    Write-Host "[2/3] git pull + guardas + build + up (Docker)..." -ForegroundColor Yellow
    & ssh @sshOpts "${USER}@${SERVER}" $remoteCommandGit
    Assert-NativeLastExit "el deploy en el servidor"
}
else {
    Write-Host "[1/4] Crear directorio remoto..." -ForegroundColor Yellow
    & ssh @sshOpts "${USER}@${SERVER}" "mkdir -p ${REMOTE_DIR}"
    Assert-NativeLastExit "la creacion del directorio remoto"

    Write-Host "[2/4] Copiar artefactos..." -ForegroundColor Yellow
    foreach ($item in $items) {
        $localPath = Join-Path $PSScriptRoot $item
        if (Test-Path $localPath) {
            Write-Host "  -> $item" -ForegroundColor Gray
            & scp @sshOpts -r $localPath "${USER}@${SERVER}:${REMOTE_DIR}/"
            Assert-NativeLastExit "la copia de $item"
        }
        else {
            Write-Host "  [SKIP] $item no encontrado" -ForegroundColor Red
        }
    }

    Write-Host "[3/4] .env.prod en el servidor (si no existe)..." -ForegroundColor Yellow
    & ssh @sshOpts "${USER}@${SERVER}" $envBootstrap
    Assert-NativeLastExit "el bootstrap de .env.prod"

    Write-Host "[4/4] guardas + build + up (Docker)..." -ForegroundColor Yellow
    & ssh @sshOpts "${USER}@${SERVER}" $remoteCommandCopy
    Assert-NativeLastExit "el deploy en el servidor"
}

Write-Host ""
Write-Host "=== Listo ===" -ForegroundColor Green
Write-Host "App:     http://${SERVER}:8102" -ForegroundColor Cyan
Write-Host "Health:  http://${SERVER}:8102/health" -ForegroundColor Cyan
Write-Host "Ready:   http://${SERVER}:8102/ready" -ForegroundColor Cyan
Write-Host "Swagger: http://${SERVER}:8102/swagger/index.html" -ForegroundColor Cyan
