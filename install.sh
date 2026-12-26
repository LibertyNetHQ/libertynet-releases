#!/usr/bin/env bash
#
# LibertyNet Node —— 一键部署脚本
# =================================================================
# 用法（普通用户即可，无需预装任何东西）：
#
#     curl -sSL https://libertynet.ai/install.sh | bash
#
# 如果这个注册中心是邀请制的，要带上邀请码（管道形式注意 `-s --`）：
#
#     curl -sSL https://libertynet.ai/install.sh | bash -s -- --invite LNINV-XXXX…
#     # 或者：LN_INVITE=LNINV-XXXX… curl -sSL https://libertynet.ai/install.sh | bash
#
# 本脚本会自动完成：
#   1. 检测操作系统与 CPU 架构（macOS / Linux，x86_64 / arm64）
#   2. 下载最新 release 预编译二进制并**强制**校验 SHA256（fail-closed：
#      校验文件缺失、内容非法、或摘要不匹配，一律中止安装并非零退出，
#      不会“跳过校验继续装”，也没有跳过开关）
#      （官方产物：linux-x86_64 / macos-arm64 / macos-x86_64；
#       其它平台如 linux-arm64 自动从源码编译）
#   3. 安装 ln-node 到 ~/.libertynet/bin
#   4. 写入默认配置并生成节点身份（Node DID）
#   5. 启动节点服务并配置后台守护：
#        macOS        → 用户级 launchd LaunchAgent（无需 sudo）
#        Linux + root → systemd 系统服务（重启自动拉起）
#        其它         → nohup 后台进程
#
# 环境变量（可选，均有默认值）：
#   LN_INVITE     邀请码         邀请制注册中心必填（等价于 --invite）
#   LN_REGISTRY   注册中心地址   默认 https://registry.libertynet.ai
#   LN_VERSION    指定版本 tag   默认 latest（拉取最新 release）
#   LN_HOME       安装目录       默认 $HOME/.libertynet
#   LN_CONSENT    资源授权       relay,inbound,compute 的逗号组合 / all / none（等价于 --consent）
#   LN_OPERATOR_DID  已有 Operator DID（公开 DID，非秘密；等价于 --operator-did）
#   LN_JSON=1     机器可读输出   （等价于 --json）
#   LN_NONINTERACTIVE=1  不读终端（等价于 --non-interactive）
#
# 资源授权（LN-NODE-PRODUCT-UPGRADE-001 Ch.18「不得默认开启未经同意的设备资源供给」）：
#   不同意 = 节点只做出站连接、不当中继、不接受入站、不装算力 provider。
#   有终端时会先展示资源与隐私说明并询问（回车 = 不同意）；无终端且没给 --consent 时一律不同意。
#
# AI Agent / 自动化部署（Ch.22，Zero-Touch ≠ Zero-Authorization）：
#   install.sh --preflight --json     只读检查，不改本机任何东西
#   install.sh --json --consent all --operator-did did:svrp:…   安装；stdout 只有一行 JSON
#   install.sh --status --json        只读健康/诊断
#   非交互时**绝不**新建 Operator 钱包、**绝不**打印助记词；
#   没给 --operator-did 就保持未绑定，之后用 `ln-node bind` 的一次性绑定码授权。
#   退出码：0 成功 · 2 参数 · 10 环境不满足 · 11 准入/邀请码 · 12 产物下载/校验
#           13 配置/身份 · 14 Operator 绑定 · 15 服务启动 · 16 --require-ready 而未就绪
#           17 卸载未完成（有残留进程/单元） · 18 已装版本不支持该操作（如 pause）
#   install.sh --uninstall [--json]   停服务、删单元/plist 与二进制，保留身份/配置，记撤销授权
#   install.sh --uninstall --purge --yes-delete-identity   连身份一起删（不可恢复）
#   install.sh --pause | --resume [--json]   暂停/恢复接新活（调用 ln-node pause|resume；老版本不支持 ⇒ 退出码 18）
#   完整接口说明：docs/wp04/AGENT-DEPLOYMENT-INTERFACE.md
#
# 说明：有预编译产物的平台约 30 秒装好；无产物的平台需本机 Rust 工具链
#       从源码编译，耗时取决于机器性能（首次通常数分钟）。
# =================================================================

set -euo pipefail

# ---- 常量与默认值 ------------------------------------------------
REPO="LibertyNetHQ/libertynet-node"
BIN_NAME="ln-node"
# ---- 服务用户与数据目录（WP-04 #347）------------------------------------------
# Linux + root + systemd 在跑：节点服务以专用系统用户跑（默认 libertynet），数据放
# ${LN_DATA_ROOT}/.libertynet（服务的 HOME = ${LN_DATA_ROOT}，与「~/.libertynet」惯例一致）。
# 只有这一种情形改默认值；显式给了 LN_HOME 的一律照用。LN_SERVICE_USER=root 保留旧行为（以 root 跑、无加固）。
# 存量：旧版以 root 装在 $HOME/.libertynet ⇒ 先照旧指向它（--status / --uninstall 看得到），
# 安装流程里再迁移（身份不换、DID 不变，见 migrate_legacy_home）。
SERVICE_USER="${LN_SERVICE_USER:-libertynet}"
LN_DATA_ROOT="${LN_DATA_ROOT:-/var/lib/libertynet}"
MIGRATE_FROM=""; MIGRATED_FROM=""
if [ -z "${LN_HOME:-}" ] && [ "${SERVICE_USER}" != "root" ] && [ "$(id -u)" = "0" ] \
   && [ "$(uname -s)" = "Linux" ] && [ -d "${LN_SYSTEMD_RUN_DIR:-/run/systemd/system}" ]; then
    if [ ! -f "${LN_DATA_ROOT}/.libertynet/node.key" ] && [ -f "$HOME/.libertynet/node.key" ] && [ ! -L "$HOME/.libertynet" ]; then
        LN_HOME="$HOME/.libertynet"; MIGRATE_FROM="$HOME/.libertynet"
    else
        LN_HOME="${LN_DATA_ROOT}/.libertynet"
    fi
fi
LN_HOME="${LN_HOME:-$HOME/.libertynet}"
# 迁移后 $HOME/.libertynet 是指向数据目录的链接（#347）。用真实路径：否则 LN_SERVICE_USER=root 回滚时
# unit 写的是链接路径，之后默认方式的 --status / --uninstall 认不出这份安装（unit 里的 ExecStart 对不上）。
# 数据根目录里的链接只在根目录和链接都归 root 时才跟（管理员把数据搬到别的盘）：旧版把 ${LN_DATA_ROOT}
# 也给了服务用户，里面的链接可能是它放的（安装时见 lock_data_root）。
if [ -L "${LN_HOME}" ] && [ -d "${LN_HOME}" ]; then
    case "$(readlink "${LN_HOME}")" in "${LN_DATA_ROOT}"/*) LN_HOME="$(readlink "${LN_HOME}")" ;; esac
    case "${LN_HOME}" in
        "${LN_DATA_ROOT}"/*)
            if [ "$(stat -c %U "${LN_DATA_ROOT}" "${LN_HOME}" 2>/dev/null | sort -u)" = "root" ]; then
                LN_HOME="$(cd -P "${LN_HOME}" && pwd)"
            fi ;;
        *) LN_HOME="$(cd -P "${LN_HOME}" && pwd)" ;;
    esac
fi
BIN_DIR="${LN_HOME}/bin"
BIN_PATH="${BIN_DIR}/${BIN_NAME}"
# 专用用户模式下 root 用的那一份（root 属主）与命令入口，见 install_root_cli。
ROOT_CLI="/usr/local/lib/libertynet/${BIN_NAME}"
CLI_ENTRY="/usr/local/bin/${BIN_NAME}"
CLI_MARK="LibertyNet install.sh root CLI entry"
ROOT_CLI_FRESH=0
CONFIG_PATH="${LN_HOME}/node.toml"
KEY_PATH="${LN_HOME}/node.key"
LOG_PATH="${LN_HOME}/node.log"
PID_PATH="${LN_HOME}/node.pid"
REGISTRY="${LN_REGISTRY:-https://registry.libertynet.ai}"
# 节点写进 node.toml 的注册中心清单，按顺序尝试，第一个答应的算数。
# 三个实例之间用签名复制持有同一份记录，所以任何一个都能回答；单实例时代
# 那台机器一挂，全网无法注册、无法心跳、无法被发现。
#
# 但 LN_REGISTRY 一旦被显式指定，清单就**只有它**：有人把节点指向自己的注册
# 中心，却被悄悄追加上公共副本，等于把他的节点送进了公网——覆盖就要覆盖干净。
if [ -n "${LN_REGISTRY:-}" ]; then
    REGISTRY_URLS="\"${REGISTRY}\""
else
    REGISTRY_URLS='"https://registry.libertynet.ai", "https://registry-2.libertynet.ai"'
fi
INVITE="${LN_INVITE:-}"
# 一台机器跑多个节点 / 批量部署（#305）时按节点给端口；只影响**新写的**配置，已有配置不动。
TRANSPORT_PORT="${LN_TRANSPORT_PORT:-4433}"
METRICS_ADDR="${LN_METRICS_ADDR:-127.0.0.1:9090}"
VERSION="${LN_VERSION:-latest}"
# ---- Agent / 授权相关（WP-04 #295 #298）----------------------------
INSTALLER_SCHEMA_VERSION="1"
JSON_MODE="${LN_JSON:-0}"
NONINTERACTIVE="${LN_NONINTERACTIVE:-0}"
MODE="install"                       # install | preflight | status | uninstall | pause | resume
PURGE=0; PURGE_CONFIRMED=0
REQUIRE_READY=0
OPERATOR_DID_ARG="${LN_OPERATOR_DID:-}"
CONSENT_ARG="${LN_CONSENT:-}"
CONSENT_SOURCE=""                    # flag | env | tty | default | existing
CONSENT_RELAY=""; CONSENT_INBOUND=""; CONSENT_COMPUTE=""
CONSENT_PATH="${LN_HOME}/consent.json"
STAGE="start"; STAGE_RC=1; LAST_ERR=""
SERVICE_MODE=""; AUTOSTART="false"; OPERATOR_STATE="unknown"; REGISTERED="unknown"
PROVIDER_STATE="not_attempted"
[ -n "${LN_CONSENT:-}" ] && CONSENT_SOURCE="env"
# 官方预编译分发镜像（node-1 上 Caddy 托管，libertynet.ai/releases/）。
# 因源码仓库为私有，匿名无法从 GitHub Releases 下载二进制；故默认主源改为此镜像，
# GitHub Releases 退为回退源（仅在仓库公开时匿名可用）。可用 LN_DOWNLOAD_BASE 覆盖。
DL_BASE="${LN_DOWNLOAD_BASE:-https://libertynet.ai/releases}"
# 版本支持窗口（WP-04 #306，Ch.23）：与产物同处发布；仓内真源 docs/lifecycle/support.json
SUPPORT_POLICY_URL="${LN_SUPPORT_POLICY_URL:-${DL_BASE}/support.json}"
# GitHub Releases 回退源（仅在源码仓库公开时匿名可用）。可覆盖，便于测试指向本地 mock。
GH_BASE="${LN_GITHUB_BASE:-https://github.com/${REPO}/releases/download}"
# 资源所有者设定的硬上限（WP-03 #282 / AT-011），写进 systemd unit，由内核 cgroup 执行。
# 节点自己在用到上限的 90% 时就停止接新活（resource monitor 读同一个 cgroup 上限），
# 所以撞上 MemoryMax 被 OOM 只会发生在节点自身失控时，不是常态。
#   LN_MEMORY_MAX  内存硬上限   默认 2G（0.1.11 实测 RSS 17~25 MB，留足 WASM 任务余量）
#   LN_CPU_QUOTA   CPU 配额     默认 200%（= 两个核）
LN_MEMORY_MAX="${LN_MEMORY_MAX:-2G}"
LN_CPU_QUOTA="${LN_CPU_QUOTA:-200%}"

# ---- 彩色日志（无 TTY 时自动降级为纯文本）------------------------
if [ -t 1 ]; then
    C_G="\033[32m"; C_Y="\033[33m"; C_R="\033[31m"; C_B="\033[1m"; C_0="\033[0m"
else
    C_G=""; C_Y=""; C_R=""; C_B=""; C_0=""
fi
info() { printf '%b==>%b %s\n' "${C_G}" "${C_0}" "$*"; }
warn() { printf '%b[!]%b %s\n' "${C_Y}" "${C_0}" "$*"; }
err()  { LAST_ERR="$*"; printf '%b[✗] %s%b\n' "${C_R}" "$*" "${C_0}" >&2; }
# 退出码按阶段给（见文件头的退出码表）：自动化调用方据此区分「环境不满足」和「下载坏了」，
# 不必去解析中文报错。人用时只看「非零」，与以前一样。
die()  { err "$*"; exit "${STAGE_RC:-1}"; }
stage() { STAGE="$1"; STAGE_RC="$2"; }

# ---- 计时（WP-04 #301，Ch.17.2）---------------------------------------
# 毫秒时钟：GNU date 有 %N；macOS 的 BSD date 没有，用系统自带的 perl；都不行就退到秒。
now_ms() {
    local n; n="$(date +%s%N 2>/dev/null)"
    case "${n}" in *N|"") ;; *) printf '%s' "$((n / 1000000))"; return ;; esac
    perl -MTime::HiRes=time -e 'printf("%d", time()*1000)' 2>/dev/null && return
    printf '%s' "$(( $(date +%s) * 1000 ))"
}
T0=""; T_ART0=""; T_ART1=""; T_CFG1=""; T_OP1=""; T_SVC1=""; T_READY=""
DL_MS=0; WAIT_MS=0; PROMPTS=0
# 等人回答的时间单独记（授权等待），不算进安装本身。
timed_read() {  # timed_read <变量名> —— 从 /dev/tty 读一行
    local t1 t2 _v=""
    t1="$(now_ms)"; read -r _v </dev/tty || _v=""; t2="$(now_ms)"
    WAIT_MS=$((WAIT_MS + t2 - t1)); PROMPTS=$((PROMPTS + 1))
    printf -v "$1" '%s' "${_v}"
}
env_json() {
    local os osver kern arch cpus mem
    os="$(uname -s)"; kern="$(uname -r)"; arch="$(uname -m)"
    if [ "${os}" = "Darwin" ]; then
        osver="macOS $(sw_vers -productVersion 2>/dev/null)"
        cpus="$(sysctl -n hw.ncpu 2>/dev/null)"; mem="$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1048576 ))"
    else
        osver="$( (. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-}") )"
        cpus="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null)"
        mem="$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)"
    fi
    printf '{"os":%s,"os_version":%s,"kernel":%s,"arch":%s,"cpus":%s,"mem_mb":%s}' \
        "$(json_str "${os}")" "$(json_str "${osver}")" "$(json_str "${kern}")" "$(json_str "${arch}")" \
        "${cpus:-null}" "${mem:-null}"
}
ms_or_null() { if [ -n "$1" ] && [ -n "$2" ]; then printf '%s' "$(( $2 - $1 ))"; else printf 'null'; fi; }
timing_json() {
    local end; end="$(now_ms)"
    local art_ms; art_ms="$(ms_or_null "${T_ART0}" "${T_ART1}")"
    local total=$(( end - ${T0:-end} ))
    local ttr; ttr="$(ms_or_null "${T0}" "${T_READY}")"
    local excl="null"
    [ "${ttr}" != "null" ] && excl=$(( ttr - DL_MS - WAIT_MS ))
    printf '{"total_ms":%s,"time_to_ready_ms":%s,"ready_excl_download_and_wait_ms":%s,"artifact_ms":%s,"download_ms":%s,"config_identity_ms":%s,"operator_ms":%s,"service_ms":%s,"registration_ms":%s,"authorization_wait_ms":%s,"prompts_answered":%s,"main_actions":%s}' \
        "${total}" "${ttr}" "${excl}" "${art_ms}" "${DL_MS}" \
        "$(ms_or_null "${T_ART1}" "${T_CFG1}")" "$(ms_or_null "${T_CFG1}" "${T_OP1}")" \
        "$(ms_or_null "${T_OP1}" "${T_SVC1}")" "$(ms_or_null "${T_SVC1}" "${T_READY}")" \
        "${WAIT_MS}" "${PROMPTS}" "$((1 + PROMPTS))"
}


# ---- 测试网告知（11 种语言）--------------------------------------
# 这个脚本会在别人的机器上装一个会显示余额和收益数字的软件。装之前必须先说清
# 三件事：这是测试网、数字不是钱、链可能被清空。
#
# 原来只有末尾一行 “⚠️ Genesis 内测…”，在几十行输出的最后，只有中文。那正好是
# 一条免责声明该长的样子——写了，但没打算被读到。现在它出现在**安装开始之前**，
# 以及安装完成之后，用读者自己的语言。
#
# 语言从 LC_ALL / LC_MESSAGES / LANG 取；取不到就是英文。curl | bash 拿不到浏览器
# 的 Accept-Language，POSIX locale 是这里唯一诚实的信号。
testnet_lang() {
    # Two things this has to survive, both found on a clean Ubuntu 24.04 (2026-08-20):
    #
    # 1. `LC_ALL=C.UTF-8` is set in the stock Ubuntu image and in a lot of cloud-init
    #    defaults. It is not a language — it is "no localisation" — but the old
    #    `${LC_ALL:-${LANG:-}}` chain took it as the answer and stopped there. Result:
    #    a machine with `LANG=zh_TW.UTF-8` got the notice in English, because LC_ALL was
    #    set to something that names no language at all. So C/POSIX are skipped rather
    #    than treated as an answer, and the search continues to LC_MESSAGES/LANG.
    #
    # 2. `LN_LANG=zh-TW` returned **Simplified**. The patterns spelled the region with an
    #    underscore (`zh_TW*`), so the BCP-47 hyphen form fell through to the bare `zh*`
    #    arm. Every other surface in this product — the Console's language menu, the docs,
    #    the App's `matchLocale` — uses the hyphen form, so this was the spelling most
    #    likely to be passed in by hand, and it was the one that silently gave a reader in
    #    Taipei the wrong script. `zh-HK` did the same.
    #
    # The tag is therefore lower-cased and both separators are folded together before
    # matching, so `zh-TW`, `zh_TW.UTF-8`, `zh-Hant` and `ZH-TW` all land on the same arm.
    local tag=""
    local candidate
    for candidate in "${LN_LANG:-}" "${LC_ALL:-}" "${LC_MESSAGES:-}" "${LANG:-}"; do
        case "${candidate}" in
            ''|C|POSIX|C.*|POSIX.*) continue ;;
        esac
        tag="${candidate}"
        break
    done
    tag="$(printf %s "${tag}" | tr 'A-Z-' 'a-z_')"
    case "${tag}" in
        zh_tw*|zh_hk*|zh_mo*|zh*hant*) printf %s 'zh-TW' ;;
        zh*) printf %s 'zh-CN' ;;
        ja*) printf %s 'ja' ;;
        ko*) printf %s 'ko' ;;
        es*) printf %s 'es' ;;
        pt*) printf %s 'pt' ;;
        de*) printf %s 'de' ;;
        fr*) printf %s 'fr' ;;
        ar*) printf %s 'ar' ;;
        hi*) printf %s 'hi' ;;
        *) printf 'en' ;;
    esac
}

testnet_notice() {
    local label headline novalue mayreset
    case "$(testnet_lang)" in
    zh-TW)
        label='測試網'
        headline='LibertyNet 目前作為測試網運行。'
        novalue='這裡顯示的代幣、餘額與收益全部是測試單位。它們沒有任何貨幣價值，不能兌換、出售或換成錢，也不代表對任何有價物的請求權。'
        mayreset='這條鏈隨時可能被重置。鏈上任何資料都不保證保留——餘額、歷史與紀錄可能在不另行通知的情況下被清空。'
        ;;
    zh-CN)
        label='测试网'
        headline='LibertyNet 目前作为测试网运行。'
        novalue='这里显示的代币、余额和收益全部是测试单位。它们没有任何货币价值，不能兑换、出售或换成钱，也不代表对任何有价物的索取权。'
        mayreset='这条链随时可能被重置。链上任何数据都不保证保留——余额、历史和记录可能在不另行通知的情况下被清空。'
        ;;
    ja)
        label='テストネット'
        headline='LibertyNet は現在テストネットとして稼働しています。'
        novalue='ここに表示されるトークン・残高・報酬はすべてテスト用の単位です。金銭的価値はなく、換金・売却・現金との交換はできず、価値のあるものに対する請求権でもありません。'
        mayreset='チェーンはいつでもリセットされる可能性があります。チェーン上のデータの保持は一切保証されません——残高・履歴・記録は予告なく消去されることがあります。'
        ;;
    ko)
        label='테스트넷'
        headline='LibertyNet은 현재 테스트넷으로 운영되고 있습니다.'
        novalue='여기에 표시되는 토큰·잔액·보상은 모두 테스트 단위입니다. 금전적 가치가 없고, 환전·판매·현금 교환이 불가능하며, 어떤 가치에 대한 청구권도 아닙니다.'
        mayreset='체인은 언제든지 초기화될 수 있습니다. 체인 위의 어떤 데이터도 보존이 보장되지 않으며, 잔액·이력·기록이 사전 통지 없이 삭제될 수 있습니다.'
        ;;
    es)
        label='RED DE PRUEBAS'
        headline='LibertyNet funciona como una red de pruebas.'
        novalue='Todos los tokens, saldos y recompensas que se muestran aquí son unidades de prueba. No tienen valor monetario, no se pueden canjear, vender ni cambiar por dinero, y no representan un derecho sobre nada de valor.'
        mayreset='La cadena puede reiniciarse en cualquier momento. No se garantiza que se conserve nada de lo que hay en ella: saldos, historial y registros pueden borrarse sin previo aviso.'
        ;;
    pt)
        label='REDE DE TESTES'
        headline='A LibertyNet está funcionando como uma rede de testes.'
        novalue='Todos os tokens, saldos e recompensas exibidos aqui são unidades de teste. Não têm valor monetário, não podem ser resgatados, vendidos ou trocados por dinheiro, e não representam direito sobre nada de valor.'
        mayreset='A rede pode ser reiniciada a qualquer momento. Nada nela tem preservação garantida — saldos, histórico e registros podem ser apagados sem aviso.'
        ;;
    de)
        label='TESTNETZ'
        headline='LibertyNet läuft als Testnetz.'
        novalue='Alle hier angezeigten Token, Guthaben und Belohnungen sind Testeinheiten. Sie haben keinen Geldwert, können nicht eingelöst, verkauft oder in Geld getauscht werden und stellen keinen Anspruch auf irgendeinen Wert dar.'
        mayreset='Die Chain kann jederzeit zurückgesetzt werden. Für nichts darauf ist der Erhalt garantiert — Guthaben, Verlauf und Aufzeichnungen können ohne Vorankündigung gelöscht werden.'
        ;;
    fr)
        label='RÉSEAU DE TEST'
        headline='LibertyNet fonctionne comme un réseau de test.'
        novalue='Tous les jetons, soldes et récompenses affichés ici sont des unités de test. Ils n'\''ont aucune valeur monétaire, ne peuvent être ni échangés, ni vendus, ni convertis en argent, et ne constituent aucun droit sur quoi que ce soit de valeur.'
        mayreset='La chaîne peut être réinitialisée à tout moment. Rien de ce qui s'\''y trouve n'\''est garanti d'\''être conservé : soldes, historique et enregistrements peuvent être effacés sans préavis.'
        ;;
    ar)
        label='شبكة اختبار'
        headline='تعمل LibertyNet حاليًا كشبكة اختبار.'
        novalue='كل الرموز والأرصدة والمكافآت المعروضة هنا هي وحدات اختبارية. ليس لها أي قيمة مالية، ولا يمكن استبدالها أو بيعها أو تحويلها إلى نقود، ولا تمثل حقًا في أي شيء ذي قيمة.'
        mayreset='قد تُعاد تهيئة السلسلة في أي وقت. لا يوجد أي ضمان بالاحتفاظ بما عليها — قد تُمحى الأرصدة والسجلات والتاريخ دون إشعار مسبق.'
        ;;
    hi)
        label='टेस्टनेट'
        headline='LibertyNet इस समय एक टेस्ट नेटवर्क के रूप में चल रहा है।'
        novalue='यहाँ दिखाए गए सभी टोकन, बैलेंस और इनाम परीक्षण इकाइयाँ हैं। इनका कोई मौद्रिक मूल्य नहीं है, इन्हें भुनाया, बेचा या पैसे में नहीं बदला जा सकता, और ये किसी भी मूल्यवान चीज़ पर दावा नहीं हैं।'
        mayreset='चेन को कभी भी रीसेट किया जा सकता है। उस पर मौजूद किसी भी चीज़ के बने रहने की गारंटी नहीं है — बैलेंस, इतिहास और रिकॉर्ड बिना सूचना के मिटाए जा सकते हैं।'
        ;;
    *)
        label='TESTNET'
        headline='LibertyNet is running as a test network.'
        novalue='Every token, balance and reward shown here is a test unit. It has no monetary value, cannot be redeemed, sold or exchanged for money, and is not a claim on anything of value.'
        mayreset='The chain can be reset at any time. Nothing on it is guaranteed to be kept — balances, history and records may be erased without notice.'
        ;;
    esac
    printf '\n%b%b[ %s ]%b\n' "${C_Y}" "${C_B}" "${label}" "${C_0}"
    printf '%b%s%b\n' "${C_B}" "${headline}" "${C_0}"
    printf '  %s\n' "${novalue}"
    printf '  %s\n\n' "${mayreset}"
}

# ---- 前置依赖检查 ------------------------------------------------
need() { command -v "$1" >/dev/null 2>&1; }

# =================================================================
# 参数
# =================================================================
# 只认一个参数。不认识的参数**直接报错退出**，不静默忽略：
# 「我明明带了 --invite」而脚本当没看见，会表现成「邀请码无效」——
# 那是一条指向错误方向的报错。
# 邀请码的形状在**进请求体之前**校验。它会被拼进一段 JSON，而一个带引号或换行的
# 「码」能改写那段 JSON —— 这是输入校验，不是美观问题。
check_invite_shape() {
    [ -n "${INVITE}" ] || return 0
    case "${INVITE}" in
        LNINV-*) ;;
        *) die "邀请码的格式不对：应该是 LNINV- 开头、后面 32 个字符。检查有没有抄错。" ;;
    esac
    # 只允许 LNINV- 加 32 个大写字母/数字（去掉了容易混的 I L O U）。
    if ! printf '%s' "${INVITE}" | grep -Eq '^LNINV-[ABCDEFGHJKMNPQRSTVWXYZ0-9]{32}$'; then
        die "邀请码里有不该出现的字符（只应有 A-Z 0-9，不含 I L O U）。检查有没有抄错。"
    fi
}

parse_args() {
    stage "args" 2
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --invite)
                [ "$#" -ge 2 ] || die "--invite 后面要跟邀请码"
                INVITE="$2"
                shift 2
                ;;
            --invite=*)
                INVITE="${1#--invite=}"
                shift
                ;;
            --consent)
                [ "$#" -ge 2 ] || die "--consent 后面要跟 relay,inbound,compute 的组合、all 或 none"
                CONSENT_ARG="$2"; CONSENT_SOURCE="flag"
                shift 2
                ;;
            --consent=*)
                CONSENT_ARG="${1#--consent=}"; CONSENT_SOURCE="flag"
                shift
                ;;
            --operator-did)
                [ "$#" -ge 2 ] || die "--operator-did 后面要跟 did:svrp:…"
                OPERATOR_DID_ARG="$2"
                shift 2
                ;;
            --operator-did=*)
                OPERATOR_DID_ARG="${1#--operator-did=}"
                shift
                ;;
            --json)
                JSON_MODE=1
                shift
                ;;
            --non-interactive)
                NONINTERACTIVE=1
                shift
                ;;
            --preflight)
                MODE="preflight"
                shift
                ;;
            --status)
                MODE="status"
                shift
                ;;
            --pause)
                MODE="pause"
                shift
                ;;
            --resume)
                MODE="resume"
                shift
                ;;
            --uninstall)
                MODE="uninstall"
                shift
                ;;
            --purge)
                PURGE=1
                shift
                ;;
            --yes-delete-identity)
                PURGE_CONFIRMED=1
                shift
                ;;
            --require-ready)
                REQUIRE_READY=1
                shift
                ;;
            --)
                shift
                ;;
            -h|--help)
                # `curl | bash` 时 $0 是 bash，不是本文件 —— 那种情况下没有文件可 sed。
                if [ -f "$0" ]; then
                    sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'
                else
                    printf '见 https://libertynet.ai/install.sh 文件头，或 docs/wp04/AGENT-DEPLOYMENT-INTERFACE.md\n'
                fi
                exit 0
                ;;
            *)
                die "不认识的参数：$1（可用：--invite --consent --operator-did --json --non-interactive --preflight --status --require-ready --uninstall --purge --yes-delete-identity）"
                ;;
        esac
    done
    # JSON 模式就是给程序读的：程序没有终端可答题，按非交互处理。
    [ "${JSON_MODE}" = "1" ] && NONINTERACTIVE=1
    # 大写规范化：注册中心哈希之前也做同一步，所以抄成小写不该变成「码不对」。
    INVITE="$(printf '%s' "${INVITE}" | tr '[:lower:]' '[:upper:]')"
    check_invite_shape
    check_operator_did_shape
    printf '%s' "${TRANSPORT_PORT}" | grep -Eq '^[0-9]{1,5}$' && [ "${TRANSPORT_PORT}" -le 65535 ] \
        || die "LN_TRANSPORT_PORT 不是合法端口：${TRANSPORT_PORT}"
    printf '%s' "${METRICS_ADDR}" | grep -Eq '^[0-9.]+:[0-9]{1,5}$' \
        || die "LN_METRICS_ADDR 应为 IP:端口（如 127.0.0.1:9090）：${METRICS_ADDR}"
    [ -n "${CONSENT_ARG}" ] && parse_consent "${CONSENT_ARG}"
    return 0
}

# Operator DID 只是公开标识，但它会被原样交给 ln-node 并写进配置 ⇒ 先校验形状。
check_operator_did_shape() {
    [ -n "${OPERATOR_DID_ARG}" ] || return 0
    if ! printf '%s' "${OPERATOR_DID_ARG}" | grep -Eq '^did:svrp:[A-Za-z0-9:._-]{4,128}$'; then
        die "Operator DID 的格式不对（应为 did:svrp:…，只含字母数字与 : . _ -）"
    fi
}

# --consent 的取值：relay / inbound / compute 的逗号组合，或 all / none。
# 不认识的词**报错**，不静默当成「不同意」—— 拼错一个词不该悄悄关掉别人以为开着的东西。
parse_consent() {
    local raw="$1" item
    CONSENT_RELAY=no; CONSENT_INBOUND=no; CONSENT_COMPUTE=no
    raw="$(printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
    for item in $(printf '%s' "${raw}" | tr ',' ' '); do
        case "${item}" in
            all)     CONSENT_RELAY=yes; CONSENT_INBOUND=yes; CONSENT_COMPUTE=yes ;;
            none)    : ;;
            relay)   CONSENT_RELAY=yes ;;
            inbound) CONSENT_INBOUND=yes ;;
            compute) CONSENT_COMPUTE=yes ;;
            *) die "--consent 里有不认识的项：${item}（可用 relay,inbound,compute / all / none）" ;;
        esac
    done
}

# ---- JSON（不依赖 jq / python：目标机器上不一定有）---------------
json_str() {
    # 转义 \ " 与控制字符；值来自本脚本自己（路径、DID、报错），不是任意二进制。
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"
    printf '"%s"' "$(printf '%s' "${s}" | tr -d '\000-\010\013\014\016-\037')"
}
json_bool() { case "$1" in yes|true|1) printf 'true' ;; no|false|0) printf 'false' ;; *) printf 'null' ;; esac; }

# 结果只往 fd 3 写（JSON 模式下 fd 3 = 原 stdout，其余全部输出已改道 stderr）。
emit_json() { [ "${JSON_MODE}" = "1" ] && printf '%s\n' "$1" >&3; return 0; }

tty_available() {
    [ "${NONINTERACTIVE}" = "1" ] && return 1
    # 只看「能不能打开」不够：没有控制终端时 /dev/tty 仍可能是可读的设备文件，
    # 真去 open 才会 ENXIO。
    ( : </dev/tty ) 2>/dev/null
}

# systemd 「在运行」而不是「有 systemctl 这个命令」（#294）。
# 判据与 sd_booted(3) 相同：/run/systemd/system 目录存在 ⇔ 本次启动由 systemd 管。
# 容器、WSL1、部分精简 VPS 上 systemctl 在、PID 1 不是 systemd ⇒ 写 unit 后
# `systemctl daemon-reload` 必失败，旧判据在那里把整次安装判死（退出码 1）。
LN_SYSTEMD_RUN_DIR="${LN_SYSTEMD_RUN_DIR:-/run/systemd/system}"
systemd_running() { [ -d "${LN_SYSTEMD_RUN_DIR}" ]; }

planned_service_mode() {
    local plat="${PLATFORM:-}"
    [ -n "${plat}" ] || case "$(uname -s)" in Linux) plat=linux ;; Darwin) plat=macos ;; esac
    if [ "${plat}" = "linux" ] && [ "$(id -u)" = "0" ] && need systemctl && systemd_running; then
        printf 'systemd'
    elif [ "${plat}" = "macos" ] && need launchctl; then
        printf 'launchd'
    else
        printf 'background'
    fi
}

# ---- 便携安装帮助函数 --------------------------------------------
# 等价于 GNU 的 `install -Dm755 SRC DST`：创建目标目录、复制文件、置 0755 权限。
# 之所以不直接用 `install -D`，是因为 macOS 自带的 BSD install 不支持 -D 选项
# （会报 "install: illegal option -- D"）。此写法在 macOS 与 Linux 上均可用。
# =================================================================
# 0) 准入：这个注册中心要不要邀请码
# =================================================================
# **在装任何东西之前**问一次 GET /api/v1/admission。
#
# 为什么不等注册被拒之后再说：那时二进制已经装好、身份已经生成、服务已经起来，
# 而用户看到的是「注册未成功」——一条指向网络问题的报错，而真实原因是没有码。
#
# 这个端点是 2026-11-21 随「驱逐与准入」一起加的。老注册中心没有它（404 / 空），
# 那时**照常安装**：没有码的机器在旧注册中心上本来就进得去，装不了才是回归。
admission_gate() {
    local body
    body="$(curl -fsS -m 15 "${REGISTRY}/api/v1/admission" || true)"
    body="$(printf '%s' "${body}" | tr -d ' \n')"
    case "${body}" in
        *'"invite_required":true'*)
            if [ -z "${INVITE}" ]; then
                err "这个注册中心是邀请制的：没有邀请码的机器注册不进来。"
                err "所以这里**不装**——装完也会被拒，只会多一台跑不起来的节点。"
                err ""
                err "拿到码之后这样装："
                err "  curl -sSL https://libertynet.ai/install.sh | bash -s -- --invite LNINV-…"
                err ""
                err "码从运营者那里拿。一个码只能用在一台机器上。"
                LAST_ERR="registry is invite-only and no invite code was given"
                exit "${STAGE_RC:-1}"
            fi
            info "邀请制注册中心，已带邀请码。"
            INVITE_REQUIRED=1
            ;;
        *'"invite_required":false'*)
            if [ -n "${INVITE}" ]; then
                info "这个注册中心当前不要求邀请码，你给的码会被忽略（留着也无妨）。"
            fi
            INVITE_REQUIRED=0
            ;;
        *)
            # 认不出的应答：可能是老版本注册中心，也可能是地址配错了。
            # 地址配错的那一半在 verify_registration 里有专门的判定，这里不抢它的活。
            INVITE_REQUIRED=0
            if [ -n "${INVITE}" ]; then
                warn "注册中心没有回答准入策略（可能是旧版本），仍会尝试核销邀请码。"
            fi
            ;;
    esac
}

# =================================================================
# 4c) 核销邀请码
# =================================================================
# 必须在**身份已生成、服务还没起**的时候做：核销要绑定本机 DID，而 DID 要等
# 身份生成；绑定没成之前把节点起来，它会去注册并被拒，日志里留下一串误导人的
# 「注册失败」。
redeem_invite() {
    [ -n "${INVITE}" ] || return 0
    local did body
    did="$(run_node --config "${CONFIG_PATH}" identity | awk '/DID:/ { print $2; exit }')"
    if [ -z "${did}" ]; then
        if [ "${INVITE_REQUIRED:-0}" = "1" ]; then
            die "读不到本机 DID（ln-node identity 无输出），无法核销邀请码"
        fi
        warn "读不到本机 DID，跳过邀请码核销。"
        return 0
    fi
    info "核销邀请码（绑定到 ${did}）..."
    body="$(curl -sS -m 20 -X POST "${REGISTRY}/api/v1/invites/redeem" \
        -H 'Content-Type: application/json' \
        --data-binary "{\"code\":\"${INVITE}\",\"did\":\"${did}\"}" || true)"
    case "$(printf '%s' "${body}" | tr -d ' \n')" in
        *'"ok":true'*)
            info "邀请码已核销，这台机器可以注册了。"
            return 0
            ;;
    esac
    # 注册中心的 `message` 就是给人看的那一句，照原样转给用户。
    err "邀请码核销失败。注册中心给的理由："
    # `"message": "…"` —— 冒号后面有空格（json.dumps 的默认分隔符）。
    # 不带那个空格的模式对真应答恒不匹配，而「没打印理由」看上去就像注册中心没给理由。
    printf '  %s\n' "$(printf '%s' "${body}" | sed -n 's/.*"message": *"\([^"]*\)".*/\1/p')"
    [ -n "${body}" ] || printf '  （注册中心没有应答，检查 %s 是否可达）\n' "${REGISTRY}"
    if [ "${INVITE_REQUIRED:-0}" = "1" ]; then
        die "这个注册中心是邀请制的，码没核销成功就不启动节点（装完也注册不进去）"
    fi
    warn "这个注册中心当前不要求邀请码，继续安装。"
    return 0
}

install_bin() {
    # $1 = 源文件；$2 = 目标路径。写临时文件再改名；目录归服务用户时以它的身份写（root 不跟随它放的链接）。
    reclaim_home
    # shellcheck disable=SC2016  # $1/$2/$t 由里面的 sh 展开
    as_home_owner sh -c 'umask 022; mkdir -p "$1" && t="$(mktemp "$1/.ln-node.XXXXXX")" || exit 1
        cat >"$t" && chmod 755 "$t" && mv -f "$t" "$2" || { rm -f "$t"; exit 1; }' \
        _ "$(dirname "$2")" "$2" <"$1" || return 1
    if root_cli_wanted; then
        install_root_cli "$1" || warn "写不了 ${ROOT_CLI}：root 没有自己的命令行副本（不影响节点运行）。"
    fi
}

# ---- root 不执行服务用户能改写的二进制 ------------------------------
# 自动更新是服务进程自己做的：在 ${BIN_DIR} 里写临时文件、留 .prev、再 rename（ln-updater），
# 所以那个目录必须归服务用户，里面的二进制 root 就不能直接执行。两条规则：
#   本脚本：run_node 以服务用户身份执行；
#   root 的命令行：${CLI_ENTRY} → root 属主的副本 ${ROOT_CLI}（来自同一份校验过的产物）。

# LN_HOME（或它所在的数据根目录）归服务用户时打印该用户名，否则什么也不打印（非 root 运行本脚本时也不打印）。
home_owner() {
    [ "$(id -u)" = "0" ] || return 0
    local o d
    for d in "${LN_DATA_ROOT}" "${LN_HOME}"; do
        case "${LN_HOME}" in "${d}"|"${d}"/*) ;; *) continue ;; esac
        o="$(stat -c %U "${d}" 2>/dev/null || true)"
        case "${o}" in
            ""|root|UNKNOWN) ;;
            libertynet|"${SERVICE_USER}") printf '%s' "${o}"; return 0 ;;
            *) if grep -qsx "User=${o}" /etc/systemd/system/libertynet-node.service; then printf '%s' "${o}"; return 0; fi ;;
        esac
    done
}

# 数据根目录归 root（服务用户只能穿过）：否则它能把整个 LN_HOME 换成别的目录或链接。安装动手之前先锁。
lock_data_root() {
    [ "$(id -u)" = "0" ] && [ -d "${LN_DATA_ROOT}" ] || return 0
    case "${LN_HOME}" in "${LN_DATA_ROOT}"/*) ;; *) return 0 ;; esac
    chown root "${LN_DATA_ROOT}"; chmod 710 "${LN_DATA_ROOT}"
    if [ -L "${LN_HOME}" ]; then
        die "${LN_HOME} 是链接（→ $(readlink "${LN_HOME}")），而服务用户可能改过它；核对后用 LN_HOME=<真实路径> 重跑"
    fi
}

# 以 LN_HOME 的属主执行；不归服务用户就原样执行。不带 root 的环境变量，也不带 fd 3。
# 那份程序可能已被服务用户换掉 ⇒ setsid：没有控制终端，就不能往 root 的终端里塞输入（TIOCSTI）。
as_home_owner() {
    local u; u="$(home_owner)"
    if [ -z "${u}" ]; then "$@"; return; fi
    local session="setsid --wait"
    # 刚装好的 root 副本是可信的；`operator --create` 要用 /dev/tty 当面问人。
    [ "$1" = "${ROOT_CLI}" ] && session=""
    # shellcheck disable=SC2086
    env -i PATH="${PATH}" HOME="${LN_HOME%/*}" TERM="${TERM:-dumb}" LANG="${LANG:-C}" \
        ${session} setpriv --no-new-privs --reuid="${u}" --regid="$(id -g "${u}")" --init-groups "$@" 3>&-
}

run_node() {
    if [ "${ROOT_CLI_FRESH}" = "1" ] && [ -n "$(home_owner)" ]; then as_home_owner "${ROOT_CLI}" "$@"
    else as_home_owner "${BIN_PATH}" "$@"; fi
}

root_cli_wanted() { [ "$(id -u)" = "0" ] && service_user_mode && [ "$(planned_service_mode)" = "systemd" ]; }

# $1 = 校验过的产物
install_root_cli() {
    local dir="${ROOT_CLI%/*}" t
    install -d -m 755 "${dir}" && t="$(mktemp "${dir}/.${BIN_NAME}.XXXXXX")" || return 1
    cp "$1" "${t}" && chmod 755 "${t}" && mv -f "${t}" "${ROOT_CLI}" || { rm -f "${t}"; return 1; }
    ROOT_CLI_FRESH=1
}

# ${CLI_ENTRY} 是不是我们放的：本函数写的入口，或旧版指向 ${BIN_PATH} 的链接。
cli_entry_is_ours() {
    grep -qsF "${CLI_MARK}" "${CLI_ENTRY}" && return 0
    [ -L "${CLI_ENTRY}" ] && [ "$(readlink -f "${CLI_ENTRY}")" = "$(readlink -f "${BIN_PATH}")" ]
}

install_cli_entry() {
    if ! root_cli_wanted; then
        # 回到以 root 运行：二进制归 root，不再需要入口与副本。
        if [ "$(id -u)" = "0" ] && grep -qsF "${CLI_MARK}" "${CLI_ENTRY}"; then rm -f "${CLI_ENTRY}" "${ROOT_CLI}"; fi
        return 0
    fi
    if { [ -e "${CLI_ENTRY}" ] || [ -L "${CLI_ENTRY}" ]; } && ! cli_entry_is_ours; then
        warn "${CLI_ENTRY} 不是本脚本放的，保留不动。root 请用 ${ROOT_CLI}，不要执行 ${BIN_PATH}。"
        return 0
    fi
    [ "${ROOT_CLI_FRESH}" = "1" ] || return 0
    local t
    install -d -m 755 "${CLI_ENTRY%/*}" && t="$(mktemp "${CLI_ENTRY%/*}/.${BIN_NAME}.XXXXXX")" || return 1
    {
        printf '#!/bin/bash\n# %s\n' "${CLI_MARK}"
        printf '# 服务用户能改写 node_bin（自动更新要用），所以 root 不直接执行它：平时用 root 属主的副本；\n'
        printf '# 回答「装着哪一版」或换回上一版的命令要用它本身，以服务用户身份执行。\n'
        printf 'node_bin=%q user=%q cli=%q\nexport HOME=%q\n' "${BIN_PATH}" "${SERVICE_USER}" "${ROOT_CLI}" "${LN_HOME%/*}"
        cat <<'EOF'
if [ "$(id -u)" = 0 ]; then
    for a in "$@"; do
        case "$a" in
            rollback|status|--version|-V)
                exec env -i PATH="$PATH" HOME="$HOME" TERM="${TERM:-dumb}" LANG="${LANG:-C}" \
                    setsid --wait setpriv --no-new-privs --reuid="$user" --regid="$(id -g "$user")" --init-groups "$node_bin" "$@" ;;
        esac
    done
fi
exec "$cli" "$@"
EOF
    } >"${t}"
    chmod 755 "${t}" && mv -f "${t}" "${CLI_ENTRY}"
}

# 接下来由 root 运行（LN_SERVICE_USER=root，或 systemd 没在跑），而目录还归服务用户 ⇒ 先收回，
# 否则就是 root 服务执行一份别人能改写的二进制。bin/ 整个丢掉（紧接着重装）：里面的 .prev 和
# 换装记录同样是服务用户能写的，root 服务启动时会照着记录把 .prev 换回来执行。
reclaim_home() {
    [ -n "$(home_owner)" ] && ! root_cli_wanted || return 0
    info "服务改以 root 运行：${LN_HOME} 收回 root 属主"
    systemctl stop libertynet-node.service >/dev/null 2>&1 || true
    # 先关上顶层目录：700 同时把 ACL 掩码清零，服务用户留下的 ACL 也进不来。
    chown root: "${LN_HOME}"; chmod 700 "${LN_HOME}"
    chown -R root: "${LN_HOME}"
    rm -rf "${BIN_DIR}"
}

# ---- 带指数退避的下载 --------------------------------------------
# 网络抖动/瞬断时自动重试，退避 1→2→4→8→16 秒（可用 LN_DL_RETRIES 调整次数）。
# $1 = URL；$2 = 输出文件。成功返回 0，用尽次数返回 1。
download_with_retry() {
    local url="$1" out="$2"
    local attempts="${LN_DL_RETRIES:-5}"
    local delay=1 i=1
    while :; do
        if curl -fSL --connect-timeout 15 --progress-bar -o "${out}" "${url}"; then
            return 0
        fi
        if [ "${i}" -ge "${attempts}" ]; then
            return 1
        fi
        warn "下载失败（第 ${i}/${attempts} 次），${delay}s 后重试…"
        sleep "${delay}"
        delay=$((delay * 2))
        i=$((i + 1))
    done
}

# =================================================================
# 1) 检测系统与架构
# =================================================================
detect_platform() {
    OS="$(uname -s)"
    ARCH="$(uname -m)"
    case "${ARCH}" in
        x86_64 | amd64) ARCH="x86_64" ;;
        arm64 | aarch64) ARCH="arm64" ;;
        *) die "不支持的 CPU 架构：${ARCH}" ;;
    esac
    case "${OS}" in
        Linux)  PLATFORM="linux" ;;
        Darwin) PLATFORM="macos" ;;
        *) die "不支持的操作系统：${OS}（仅支持 Linux / macOS）" ;;
    esac
    info "检测到系统：${C_B}${PLATFORM} / ${ARCH}${C_0}"
}

# =================================================================
# 2) 获取二进制：预编译优先，否则从源码编译
# =================================================================

# 拉取最新 release 的 tag 名（无 jq 依赖，用 grep/sed 解析）。
# 主源：官方镜像 ${DL_BASE}/latest.txt（纯文本一行 tag，如 v0.1.1）——仓库私有时也可匿名取。
# 回退：GitHub Releases API（仅在仓库公开时匿名可用）。
latest_release_tag() {
    local tag
    tag="$(curl -fsSL --retry 3 --retry-delay 1 --connect-timeout 15 "${DL_BASE}/latest.txt" 2>/dev/null \
        | tr -d ' \t\r\n')"
    if [ -n "${tag}" ]; then
        printf '%s\n' "${tag}"
        return 0
    fi
    local api="https://api.github.com/repos/${REPO}/releases/latest"
    # 内置 3 次重试，避免 API 瞬时抖动导致取不到 tag。
    curl -fsSL --retry 3 --retry-delay 1 --connect-timeout 15 "${api}" 2>/dev/null \
        | grep -m1 '"tag_name"' \
        | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/'
}

# 拥有官方预编译 release 产物的平台（与 .github/workflows/release.yml 的
# 构建矩阵一一对应）。其余平台（如 linux-arm64）回退到源码编译。
PREBUILT_SLUGS="linux-x86_64 macos-arm64 macos-x86_64"

# 判断 "${PLATFORM}-${ARCH}" 是否有预编译产物。
has_prebuilt() {
    local slug="$1" s
    for s in ${PREBUILT_SLUGS}; do
        [ "${s}" = "${slug}" ] && return 0
    done
    return 1
}

# 下载并校验完的产物，在装进 PATH 之前先问它一句：这台机器的 libc 能不能把它拉起来。
#
# 为什么需要这道闸：官方 linux-x86_64 产物是**动态链接**的（实测
# `ldd ln-coordination-node` → libssl.so.3 / libcrypto.so.3 / libc.so.6）。glibc 比产物
# 构建时更旧的机器上，它在启动那一刻就被动态加载器拒掉，报的是
# `version \`GLIBC_2.xx' not found` —— 而这条消息会被读成「二进制坏了」或者「装坏了」，
# 于是真正的原因（发行版太旧）要排查很久才会浮出来。SHA256 校验管不了这件事：
# 摘要对得上，只说明下载的是那一份，不说明这台机器跑得动它。
#
# **判据取自产物自己，不写死版本号。** 这里不比较「glibc >= 2.xx」那样的常量 ——
# 产物需要什么版本，是它构建环境决定的、会随发布变化的事实；把它固化成脚本里的
# 一个数字，下一次产物换基础镜像时这个数字就开始说谎（而且是沉默地说谎）。
# `ldd` 直接把缺哪个版本符号告诉我们，它是自描述的。
#
# 退出方向：fail-closed，和 SHA256 那道闸一致，并且没有跳过开关。
glibc_gate() {
    local artifact="$1"

    # macOS 不走 glibc；Mach-O 产物的兼容性由 install_binary 的平台分支与
    # Gatekeeper 处理，这里不插手。
    [ "${PLATFORM}" = "linux" ] || return 0

    if ! need ldd; then
        # `ldd` 是 glibc 自带的。Linux 上它不在，基本意味着这台机器的 libc 不是 glibc
        # （musl / Alpine 最常见），而官方产物链接的是 glibc ⇒ 装上去也起不来。
        die "未找到 ldd：这台机器的 libc 似乎不是 glibc，而官方预编译产物是针对 glibc 构建的；" \
            "拒绝安装。请改用源码编译（见 README 的「从源码编译」），或换一台 glibc 发行版。"
    fi

    local out
    out="$(ldd "${artifact}" 2>&1 || true)"

    # 静态链接的产物没有 glibc 依赖可谈 —— 这是「放行」，不是「检查不出来」。
    case "${out}" in
        *"not a dynamic executable"*|*"statically linked"*)
            info "glibc 闸：产物是静态链接，无 glibc 版本要求"
            return 0
            ;;
    esac

    # 动态加载器会把缺的东西逐条列出来。有任何一条 ⇒ 这台机器跑不动它。
    #
    # 两种现实情形都会命中这里，而**诊断不一样，出路也不一样**，所以文案要分开 ——
    # 实测过：Alpine 上 `ldd` 存在（是 musl 的包装），输出是
    # `Error relocating …: __snprintf_chk: symbol not found`，也含 "not found"。
    # 如果这里统一报「glibc 版本不足」，会把人送去升级一个这台机器压根没有的东西。
    if printf '%s\n' "${out}" | grep -q "not found"; then
        local missing host
        missing="$(printf '%s\n' "${out}" | grep "not found" | sed 's/^[[:space:]]*//' | head -5)"
        host="$(ldd --version 2>&1 | head -1)"
        case "${host}" in
            *musl*)
                die "这台机器的 libc 是 musl，而官方预编译产物是针对 glibc 构建的，拒绝安装。" \
                    "这台机器：${host}；加载器报的缺失符号：" \
                    "${missing}" \
                    "这不是版本太旧，是 libc 实现不同 —— 升级发行版**不会**解决它。" \
                    "出路：改用源码编译（见 README 的「从源码编译」），或换一台 glibc 发行版。"
                ;;
            *)
                die "glibc 版本不足，拒绝安装。" \
                    "这台机器：${host}；产物缺少的符号版本：" \
                    "${missing}" \
                    "官方预编译产物是动态链接的，起不来的表现会像「二进制坏了」，所以在这里拦住而不是等它启动失败。" \
                    "出路：升级发行版，或改用源码编译（见 README 的「从源码编译」）。"
                ;;
        esac
    fi

    info "glibc 闸通过（$(ldd --version 2>&1 | head -1)）"
}

# 下载预编译二进制并校验 SHA256。
# 参数：$1 = release tag，$2 = 平台标识（linux-x86_64 / macos-arm64 / macos-x86_64）。
# 资产命名 ln-node-<tag>-<platform>-<arch> 必须与 release.yml、ln-updater 一致。
# =================================================================
# 来源真实性：Sigstore keyless 签名（WP-04 #292）
# =================================================================
# SHA256 只防传输损坏 —— 它和二进制来自同一个地方，能换二进制的人也能换它。签名补上「是谁发的」：
# <asset>.sigstore.json（cosign bundle）里的证书身份必须是本仓的 release.yml@refs/tags/<tag>，
# 颁发者必须是 GitHub Actions OIDC，且在 Rekor 透明日志里有记录。私钥不存在（keyless），没人能偷。
#
# LN_VERIFY_SIGNATURE：
#   auto（默认）有 bundle 且本机有 cosign ⇒ 验，验不过 fail-closed；有 bundle 没 cosign ⇒ 警告后继续
#                （仍有 SHA256）；没有 bundle ⇒ 记 absent 后继续 —— 现存版本（≤ v0.1.11）都没签名，
#                默认强制会让所有安装失败。
#   require     没 bundle / 没 cosign / 验不过 ⇒ 一律拒装（退出码 12）。签名版本发布后，自动化应该用它。
#   off         不验（只为排障；结果 JSON 里会明写 off）。
# LN_SIGNATURE_IDENTITY_REGEXP：覆盖证书身份（只用于 internal 通道测试；默认只认 release.yml@refs/tags/<tag>）。
SIG_POLICY="${LN_VERIFY_SIGNATURE:-auto}"
SIG_STATE="not_checked"; SIG_NOTE=""
verify_sigstore() {  # <文件> <asset> <tag> <主源> <回退源>；失败时设 SIG_NOTE 并返回 1
    local f="$1" asset="$2" tag="$3" base="$4" gh_base="$5" b="$1.sigstore.json"
    case "${SIG_POLICY}" in auto|require|off) ;; *) SIG_NOTE="LN_VERIFY_SIGNATURE 只能是 auto / require / off"; return 1 ;; esac
    if [ "${SIG_POLICY}" = "off" ]; then SIG_STATE="off"; warn "已按 LN_VERIFY_SIGNATURE=off 跳过来源签名校验"; return 0; fi
    if ! curl -fsSL -o "${b}" "${base}/${asset}.sigstore.json" 2>/dev/null \
        && ! curl -fsSL -o "${b}" "${gh_base}/${asset}.sigstore.json" 2>/dev/null; then
        rm -f "${b}"
        if [ "${SIG_POLICY}" = "require" ]; then SIG_STATE="absent"; SIG_NOTE="没有 ${asset}.sigstore.json 签名文件，而 LN_VERIFY_SIGNATURE=require；拒绝安装。"; return 1; fi
        SIG_STATE="absent"; info "该版本没有来源签名（${asset}.sigstore.json）；仅凭 SHA256 校验。"; return 0
    fi
    if ! need cosign; then
        if [ "${SIG_POLICY}" = "require" ]; then SIG_STATE="unverified_no_cosign"; SIG_NOTE="需要 cosign 才能校验来源签名（LN_VERIFY_SIGNATURE=require）；拒绝安装。"; return 1; fi
        SIG_STATE="unverified_no_cosign"; warn "有来源签名但本机没有 cosign，未校验（装 cosign 后重跑，或用 LN_VERIFY_SIGNATURE=require 强制）。"; return 0
    fi
    local idargs
    if [ -n "${LN_SIGNATURE_IDENTITY_REGEXP:-}" ]; then
        idargs="--certificate-identity-regexp=${LN_SIGNATURE_IDENTITY_REGEXP}"
    else
        idargs="--certificate-identity=https://github.com/${REPO}/.github/workflows/release.yml@refs/tags/${tag}"
    fi
    if cosign verify-blob --bundle "${b}" "${idargs}" \
            --certificate-oidc-issuer https://token.actions.githubusercontent.com "${f}" >/dev/null 2>&1; then
        SIG_STATE="verified"; info "来源签名校验通过（Sigstore：${REPO} 的发布流水线签发，已入透明日志）"; return 0
    fi
    SIG_STATE="invalid"; SIG_NOTE="来源签名校验失败（${asset}.sigstore.json 与文件或发布身份不符）；拒绝安装。"
    return 1
}

download_prebuilt() {
    local tag="$1" slug="$2"
    local asset="${BIN_NAME}-${tag}-${slug}"
    # 主源 = 官方镜像 ${DL_BASE}/<tag>/<asset>（node-1，libertynet.ai，仓库私有也可匿名下）。
    # 回退源 = GitHub Releases（仓库公开时匿名可用）。
    local base="${DL_BASE}/${tag}"
    local gh_base="${GH_BASE}/${tag}"
    local tmp; tmp="$(mktemp -d)"
    # 注意：不要用 `trap ... RETURN` 清理 tmp。bash（未开 functrace）的 RETURN
    # trap 不会自动解除，会泄漏到调用者 install_binary 的 return；届时 tmp 已出
    # 作用域，在 `set -u` 下触发 “tmp: unbound variable”，导致预编译安装装完二进制
    # 就中止（不写配置/身份/服务）。改为在各返回点显式清理。
    info "下载预编译二进制 ${asset} ..."
    # 依次尝试：官方镜像（主源）→ GitHub Releases（回退）→ LN_MIRROR（可选自定义备用）。
    # 每个源都带指数退避重试。任一成功即停止。
    local got_bin=0 t_dl0; t_dl0="$(now_ms)"
    if download_with_retry "${base}/${asset}" "${tmp}/${asset}"; then
        got_bin=1
    elif download_with_retry "${gh_base}/${asset}" "${tmp}/${asset}"; then
        warn "镜像主源不可用，改用 GitHub Releases"
        got_bin=1
    elif [ -n "${LN_MIRROR:-}" ] && download_with_retry "${LN_MIRROR%/}/${asset}" "${tmp}/${asset}"; then
        warn "改用自定义备用源：${LN_MIRROR}"
        got_bin=1
    fi
    DL_MS=$(( DL_MS + $(now_ms) - t_dl0 ))
    if [ "${got_bin}" != "1" ]; then
        warn "预编译二进制下载失败（镜像 / GitHub / 备用源均失败：${asset}）"
        rm -rf "${tmp}"
        return 1
    fi

    # SHA256 校验 —— fail-closed（安全红线，不要改回 fail-open）。
    #
    # 历史缺陷：这里曾经是「校验文件缺失只告警不阻断」，攻击者只要让 <asset>.sha256
    # 返回 404（劫持 DNS / 中间人 / 镜像被污染时删掉校验文件即可），完整性校验就被
    # 整段跳过，被篡改的二进制照样装进用户机器并以守护进程常驻。
    #
    # 现在的规则，三种失败一律 die（非零退出，绝不继续安装、也不回退到源码编译）：
    #   1. 校验文件取不到（镜像与 GitHub 回退都失败）
    #   2. 校验文件内容不是合法的 64 位十六进制摘要（空文件 / HTML 错误页 / 被截断）
    #   3. 实际摘要与期望摘要不一致
    # 没有跳过开关：任何 “LN_SKIP_CHECKSUM” 之类的逃生门都会把这个洞原样带回来。
    info "校验 SHA256 ..."
    if ! curl -fsSL -o "${tmp}/${asset}.sha256" "${base}/${asset}.sha256" 2>/dev/null \
        && ! curl -fsSL -o "${tmp}/${asset}.sha256" "${gh_base}/${asset}.sha256" 2>/dev/null; then
        rm -rf "${tmp}"
        die "未找到 SHA256 校验文件（${asset}.sha256，镜像与 GitHub 回退均失败）；" \
            "拒绝安装未经校验的二进制。请稍后重试或到 https://github.com/LibertyNetHQ/libertynet-releases 报告。"
    fi
    local want got
    want="$(awk 'NR==1{print $1}' "${tmp}/${asset}.sha256" | tr -d ' \t\r\n')"
    # 合法性检查：必须是 64 位小写十六进制。挡住空文件 / 被 Caddy 返回的 HTML
    # 错误页 / 传输截断 —— 否则 "want" 是垃圾串，比对必然不等，报错信息也会误导。
    if ! printf '%s' "${want}" | grep -qiE '^[0-9a-f]{64}$'; then
        rm -rf "${tmp}"
        die "SHA256 校验文件内容非法（不是 64 位十六进制摘要）：'${want}'；拒绝安装。"
    fi
    if need sha256sum; then
        got="$(sha256sum "${tmp}/${asset}" | awk '{print $1}')"
    else
        got="$(shasum -a 256 "${tmp}/${asset}" | awk '{print $1}')"
    fi
    if [ "$(printf '%s' "${want}" | tr 'A-F' 'a-f')" != "$(printf '%s' "${got}" | tr 'A-F' 'a-f')" ]; then
        rm -rf "${tmp}"
        die "SHA256 校验失败：期望 ${want}，实际 ${got}；拒绝安装。"
    fi
    info "SHA256 校验通过"
    verify_sigstore "${tmp}/${asset}" "${asset}" "${tag}" "${base}" "${gh_base}" || { rm -rf "${tmp}"; die "${SIG_NOTE}"; }

    # 顺序是有意的：先确认下载的是那一份（SHA256），再确认这台机器跑得动它（glibc）。
    # 反过来的话，一个被换掉的产物会先被问「你能跑吗」，那个问题对攻击者毫无约束力。
    glibc_gate "${tmp}/${asset}"

    install_bin "${tmp}/${asset}" "${BIN_PATH}"

    # macOS：curl 下载的文件通常没有 quarantine 属性，但个别环境会带上，
    # 导致 Gatekeeper 拦截未签名二进制。尽力清除，失败无妨。
    if [ "${PLATFORM}" = "macos" ] && need xattr; then
        xattr -d com.apple.quarantine "${BIN_PATH}" 2>/dev/null || true
    fi

    rm -rf "${tmp}"
}

# 从源码编译（macOS / arm64 / 无 release 时的回退路径）
build_from_source() {
    need git   || die "从源码编译需要 git，请先安装后重试"
    need cargo || die "从源码编译需要 Rust 工具链（cargo），请安装：https://rustup.rs 后重试"

    local src="${LN_HOME}/src"
    info "从源码编译（平台无预编译产物，耗时较长）..."
    if [ "$(id -u)" = "0" ]; then
        # root 不在 ${LN_HOME} 里编译：服务用户能改那里的源码、build.rs 和 cargo 配置。
        src="$(mktemp -d "${HOME}/.ln-node-build.XXXXXX")"
        git clone --depth 1 "https://github.com/${REPO}.git" "${src}" --quiet || { rm -rf "${src}"; die "取源码失败"; }
    elif [ -d "${src}/.git" ]; then
        git -C "${src}" fetch --depth 1 origin main --quiet && \
            git -C "${src}" reset --hard origin/main --quiet
    else
        rm -rf "${src}"
        git clone --depth 1 "https://github.com/${REPO}.git" "${src}" --quiet
    fi

    ( cd "${src}" && cargo build --release --bin "${BIN_NAME}" )
    install_bin "${src}/target/release/${BIN_NAME}" "${BIN_PATH}"
    if [ "$(id -u)" = "0" ]; then rm -rf "${src}"; fi
}

install_binary() {
    as_home_owner mkdir -p "${BIN_DIR}"

    local slug="${PLATFORM}-${ARCH}"
    local tag="${VERSION}"
    if [ "${tag}" = "latest" ]; then
        tag="$(latest_release_tag || true)"
    fi
    # 预编译优先。PREBUILT_SLUGS 之外的平台（如 linux-arm64，#300）不再一律回退源码编译：
    # 先问镜像这个 tag 有没有这个平台的产物 —— 有就照常下载 + 强制 SHA256 校验，没有才编译。
    # 这样「新平台的产物随某次发布上了镜像」不需要再改一次安装脚本，也不会在产物还没上的版本上 404。
    if [ -n "${tag}" ] && { has_prebuilt "${slug}" || mirror_has_prebuilt "${tag}" "${slug}"; }; then
        if download_prebuilt "${tag}" "${slug}"; then
            info "已安装预编译二进制（${tag} / ${slug}）→ ${BIN_PATH}"
            return
        fi
        warn "无可用预编译 release（${slug}），改为从源码编译"
    else
        warn "平台 ${slug} 在 ${tag:-（未知版本）} 暂无预编译产物，改为从源码编译"
    fi
    build_from_source
    info "已从源码编译并安装 → ${BIN_PATH}"
}

# 镜像上这个 tag 有没有这个平台的二进制。只看二进制本身：有二进制而 .sha256 缺失或不符时，
# 照常进 download_prebuilt 由它 fail-closed 拒装 —— 不能因为「校验文件不见了」就悄悄换一条路走
# （与表内平台同一条规则；05 号「校验文件 404」在 arm64 runner 上实测钉住了这一点）。
mirror_has_prebuilt() {
    local tag="$1" slug="$2"
    curl -fsSI -m 15 -o /dev/null "${DL_BASE}/${tag}/${BIN_NAME}-${tag}-${slug}" 2>/dev/null
}

# =================================================================
# 3) 写入配置（若不存在）
# =================================================================
write_config() {
    if [ -f "${CONFIG_PATH}" ]; then
        info "配置已存在，保留不覆盖：${CONFIG_PATH}"
        return
    fi
    info "写入默认配置 → ${CONFIG_PATH}（注册中心：${REGISTRY}）"
    mkdir -p "${LN_HOME}"
    cat > "${CONFIG_PATH}" <<EOF
# LibertyNet Node 配置 —— 由 install.sh 生成
[identity]
key_file = "${KEY_PATH}"
auto_generate = true

[transport]
bind_port = ${TRANSPORT_PORT}
alpn = ["libertynet/svrp/1"]

[relay]
urls = []
region = "default"

[discovery]
# 公共注册中心，按顺序 failover（可用 LN_REGISTRY 环境变量覆盖为单个地址）
api_urls = [${REGISTRY_URLS}]
registry_urls = [${REGISTRY_URLS}]
heartbeat_interval_secs = 60
# 这张清单只写**意愿**，不写**构成**。
#
# delivery:receipt（这台机器会为一次交付签接收端收据）**不要写进这里**，哪怕车队
# 普查按这个词数「并网了几台」。它由二进制自己宣告 —— 编译进了交付处理的那份构建
# 才会报它（crates/ln-agent/src/delivery.rs 的 DELIVERY_RECEIPT_CAP，由
# resource::declared_capabilities 并进自述）。
#
# 写进配置的后果：一台跑 v0.1.6 / v0.1.7 的机器（那两版里交付处理整个文件都不存在）
# 也能宣告它。注册中心会如实记下、候选筛选会选中、协调器会把活派给它，然后它答不上来。
# 那不是「没并网」，是在注册中心里说谎 —— 比 0 更糟，而且不报错。
#
# 这段注释里没有反引号，是有意的：它被写进配置文件的方式是 shell 的 <<EOF 与
# PowerShell 的可展开 here-string，两者都会把反引号当成语法（命令替换 / 转义符），
# 而 bash -n 看不出来。
capabilities = [$(policy_capabilities)]

# 资源授权（Ch.18）：下面两项由安装时的同意决定，记录在 ${CONSENT_PATH}。
# 改主意：重跑安装并带 --consent relay,inbound（或 none），不必手改。
[policy]
enabled = true
allow_relay = $(policy_bool "${CONSENT_RELAY}")
accept_inbound = $(policy_bool "${CONSENT_INBOUND}")

[agent]
tick_interval_secs = 30
evidence_enabled = true

[metrics]
enabled = true
bind_addr = "${METRICS_ADDR}"
EOF
}

policy_bool() { [ "$1" = "yes" ] && printf 'true' || printf 'false'; }
# 宣告的能力必须与授权一致：没同意当中继却在注册中心里宣告 relay，是在注册中心里说谎。
policy_capabilities() {
    if [ "${CONSENT_RELAY}" = "yes" ]; then printf '"relay", "inference"'; else printf '"inference"'; fi
}

# =================================================================
# 3a) 资源授权（Ch.18 首跑：不得默认开启未经同意的资源供给）
# =================================================================
# 决定顺序：--consent / LN_CONSENT ＞ 终端询问（仅全新安装）＞ 已有安装保持原样 ＞ 不同意。
decide_consent() {
    if [ -n "${CONSENT_RELAY}" ]; then
        return 0   # parse_args 已按 --consent / LN_CONSENT 定好
    fi
    if [ -f "${CONFIG_PATH}" ]; then
        # 已有安装、这次没给 --consent：配置一个字都不动（向后兼容，CLAUDE.md §10）。
        # 只把现状读出来用于汇报与 provider 判定。
        CONSENT_SOURCE="existing"
        CONSENT_RELAY=no; CONSENT_INBOUND=no; CONSENT_COMPUTE=no
        grep -Eq '^[[:space:]]*allow_relay[[:space:]]*=[[:space:]]*true' "${CONFIG_PATH}" && CONSENT_RELAY=yes
        grep -Eq '^[[:space:]]*accept_inbound[[:space:]]*=[[:space:]]*true' "${CONFIG_PATH}" && CONSENT_INBOUND=yes
        if [ -f "${CONSENT_PATH}" ] && grep -q '"compute":[[:space:]]*true' "${CONSENT_PATH}"; then
            CONSENT_COMPUTE=yes
        fi
        return 0
    fi
    if tty_available; then
        consent_prompt
        return 0
    fi
    CONSENT_SOURCE="default"
    CONSENT_RELAY=no; CONSENT_INBOUND=no; CONSENT_COMPUTE=no
    warn "无交互终端且没有给 --consent：不开启任何资源供给（只做出站连接）。"
    warn "要提供资源，重跑并带 --consent all（或 relay,inbound,compute 的组合）。"
}

# 首跑六问（Ch.18）。回车 = 不同意。
consent_prompt() {
    printf '\n%b资源授权 —— 开始之前请看清楚%b\n' "${C_B}" "${C_0}"
    printf '  这是什么：  参与 LibertyNet 基础设施网络的节点软件。\n'
    printf '  会做什么：  只做你在下面同意的事。不同意 = 只做出站连接、不为别人转发流量。\n'
    printf '  用多少资源：中继/入站会占用网络带宽与少量 CPU；算力 provider 会运行计算任务（CPU）。\n'
    printf '              实际用量随时可看：ln-node status / ln-node doctor。\n'
    printf '  隐私边界：  节点身份是本机生成的密钥（%s），不上传；不读取你的个人文件。\n' "${KEY_PATH}"
    printf '              注册中心能看到本机 DID、对外地址与宣告的能力。\n'
    printf '  收益：      测试网 Credits 只是测试单位，不是现金；只有真实有效的贡献才计入。\n'
    printf '  怎么停：    ln-node stop；撤销授权：重跑安装并带 --consent none。\n\n'
    printf '  同意本机：① 为网络中继流量 ② 接受入站连接 ③ 安装算力 provider 运行计算任务？\n'
    printf '  [y] 同意全部   [N] 都不同意（默认）> '
    local ans=""
    timed_read ans
    case "$(printf '%s' "${ans}" | tr '[:upper:]' '[:lower:]')" in
        y|yes|是)
            CONSENT_RELAY=yes; CONSENT_INBOUND=yes; CONSENT_COMPUTE=yes ;;
        *)
            CONSENT_RELAY=no; CONSENT_INBOUND=no; CONSENT_COMPUTE=no
            info "未同意：节点只做出站连接，不提供中继、入站与算力。" ;;
    esac
    CONSENT_SOURCE="tty"
}

# 已有配置 + 这次显式给了 --consent ⇒ 只改 [policy] 两项与 relay 能力宣告，其余一字不动。
apply_consent_to_existing() {
    [ -f "${CONFIG_PATH}" ] || return 0
    case "${CONSENT_SOURCE}" in flag|env) ;; *) return 0 ;; esac
    local tmp="${CONFIG_PATH}.consent.$$"
    awk -v relay="$(policy_bool "${CONSENT_RELAY}")" -v inbound="$(policy_bool "${CONSENT_INBOUND}")" '
        /^\[/ { sec=$0 }
        sec=="[policy]" && /^[[:space:]]*allow_relay[[:space:]]*=/    { print "allow_relay = " relay; next }
        sec=="[policy]" && /^[[:space:]]*accept_inbound[[:space:]]*=/ { print "accept_inbound = " inbound; next }
        sec=="[discovery]" && /^[[:space:]]*capabilities[[:space:]]*=/ {
            line=$0
            gsub(/"relay",[[:space:]]*/, "", line); gsub(/,[[:space:]]*"relay"/, "", line); gsub(/"relay"/, "", line)
            if (relay == "true") { sub(/\[/, "[\"relay\", ", line); sub(/, \]/, "]", line) }
            print line; next
        }
        { print }
    ' "${CONFIG_PATH}" >"${tmp}" && mv "${tmp}" "${CONFIG_PATH}"
    info "已按 --consent 更新资源授权：relay=$(policy_bool "${CONSENT_RELAY}") inbound=$(policy_bool "${CONSENT_INBOUND}")"
}

# 同意记录：谁、何时、以什么方式同意了什么。机器可读，供 Operator Console / 审计读取。
write_consent_record() {
    case "${CONSENT_SOURCE}" in existing) return 0 ;; esac
    mkdir -p "${LN_HOME}"
    local now; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '{"schema":"ln.consent/v1","recorded_at":%s,"source":%s,"relay":%s,"inbound":%s,"compute":%s}\n' \
        "$(json_str "${now}")" "$(json_str "${CONSENT_SOURCE}")" \
        "$(json_bool "${CONSENT_RELAY}")" "$(json_bool "${CONSENT_INBOUND}")" "$(json_bool "${CONSENT_COMPUTE}")" \
        >"${CONSENT_PATH}"
}

# =================================================================
# 4) 生成节点身份（DID）
# =================================================================
generate_identity() {
    if [ -f "${KEY_PATH}" ]; then
        info "已存在节点身份，复用现有 DID："
        run_node --config "${CONFIG_PATH}" identity || true
        # 存量迁移：旧版本落下的 0644 私钥收紧到 0600。不换密钥，DID 不变。
        chmod 600 "${KEY_PATH}" || warn "无法 chmod 600 ${KEY_PATH}，请手工处理"
        return
    fi
    info "生成节点身份（DID）..."
    run_node --config "${CONFIG_PATH}" identity --generate
    # WP-03 #291：0.1.12+ 的 ln-node 本身就以 0600 落盘；这里再收一次，覆盖用旧二进制
    # 生成的情况（umask 0022 ⇒ 0644，同机其他用户可读私钥）。
    chmod 600 "${KEY_PATH}"
    chmod 700 "${LN_HOME}" 2>/dev/null || true
}

# =================================================================
# 4b) 绑定到 Operator 钱包（资产归属主体）
# =================================================================
# Node 干活赚的 Credits 归 Operator。已绑定则跳过；否则询问「已有/新建」。
#
# 状态如实报（#372-2，WP-06 AT-006 实测）：`operator --bind <DID>` / `--create` 只把 Operator DID 写进本机
# node.toml，是**本地声明**；注册中心里的归属要 Operator 在 Console 里批准一次性绑定码（`ln-node bind`，
# 双签）才成立 —— 声明后运营者 `/v1/operator/me/nodes` 实测 count=0。所以这里只报 `declared`，
# 不报 `bound`，并在 next_actions 里给出 `ln-node bind`。本机无法、也不去替注册中心确认归属。
# 交互从 /dev/tty 读取，兼容 `curl … | bash` 管道；无 tty 时默认自动新建，
# 由 ln-node 打印助记词并（尽力）存入 Keychain。
bind_operator() {
    # 已绑定则复用
    if grep -q '^operator_did' "${CONFIG_PATH}" 2>/dev/null; then
        info "本机已声明 Operator，复用："
        run_node --config "${CONFIG_PATH}" operator || true
        OPERATOR_STATE="declared"
        return
    fi

    info "绑定到你的 Operator 钱包（Node 干活，赚的 Credits 归你的钱包）"

    # 给了公开的 Operator DID ⇒ 直接绑定。绑定只记录公开 DID，本机不碰任何私钥/助记词。
    if [ -n "${OPERATOR_DID_ARG}" ]; then
        run_node --config "${CONFIG_PATH}" operator --bind "${OPERATOR_DID_ARG}" \
            || die "绑定 Operator DID 失败：${OPERATOR_DID_ARG}"
        OPERATOR_STATE="declared"
        return
    fi

    # 无终端（AI Agent、cloud-init、CI、`--json`）：**不新建钱包**（#298）。
    #
    # 以前这里会自动 `operator --create`，而那条命令把 12 个助记词打到 stdout ——
    # 无人值守时 stdout 就是 Agent / CI 的日志，等于把钱包恢复短语写进了日志；
    # 没有 Keychain 的 Linux 上那还是唯一一份，没人抄 ⇒ 钱包从第一秒起就无法恢复。
    # 两头都是错的。正确的无人值守绑定是：给 --operator-did，或之后走 `ln-node bind`
    # 的一次性绑定码（Operator 在 Console 里自己授权）。
    if ! tty_available; then
        OPERATOR_STATE="unbound"
        warn "无交互终端：不自动新建 Operator 钱包（不会生成、不会打印助记词）。"
        warn "绑定方式二选一：重跑并带 --operator-did did:svrp:…，或运行 ln-node bind 拿一次性绑定码。"
        return 0
    fi

    local choice=""
    printf "  你有 LibertyNet Operator 钱包吗？\n"
    printf "  [1] 有 → 输入 Operator DID 绑定\n"
    printf "  [2] 没有 → 我帮你创建一个（默认）\n"
    printf "  > "
    timed_read choice

    if [ "${choice}" = "1" ]; then
        local did=""
        printf "  请输入 Operator DID（did:svrp:...）：> "
        timed_read did
        if [ -n "${did}" ]; then
            OPERATOR_DID_ARG="${did}"
            check_operator_did_shape
            run_node --config "${CONFIG_PATH}" operator --bind "${did}" \
                || die "绑定 Operator DID 失败：${did}"
            OPERATOR_STATE="declared"
            return
        fi
        warn "未输入 DID，改为创建新钱包"
    fi

    # 新建（仅限有人坐在终端前）：ln-node 生成身份+助记词、当面抽查、写 Keychain、写 operator_did
    run_node --config "${CONFIG_PATH}" operator --create
    OPERATOR_STATE="declared"
}

# =================================================================
# 5) 启动服务
# =================================================================

# Linux + root + systemd：安装并启用系统服务（重启后自动拉起）
# 服务是否以专用用户跑（只在 systemd 路径上有意义）
service_user_mode() { [ "${SERVICE_USER}" != "root" ]; }

# 存量 root 安装 → 数据目录（WP-04 #347）。不换密钥：整目录搬走，DID 前后比对，不一致就搬回去。
# 旧路径留一个符号链接，root 在 shell 里 `ln-node identity` 照旧能用。
migrate_legacy_home() {
    [ -n "${MIGRATE_FROM}" ] || return 0
    [ "$(planned_service_mode)" = "systemd" ] || { MIGRATE_FROM=""; return 0; }
    local src="${MIGRATE_FROM}" dst="${LN_DATA_ROOT}/.libertynet" d0 d1
    info "迁移存量安装：${src} → ${dst}（服务改以 ${SERVICE_USER} 运行；身份不变）"
    d0="$("${src}/bin/${BIN_NAME}" --config "${src}/node.toml" identity 2>/dev/null | awk '/DID:/ { print $2; exit }' || true)"
    systemctl stop libertynet-node.service >/dev/null 2>&1 || true
    mkdir -p "${LN_DATA_ROOT}"; chown root: "${LN_DATA_ROOT}"; chmod 700 "${LN_DATA_ROOT}"
    [ ! -e "${dst}" ] || die "迁移目标 ${dst} 已存在但没有 node.key —— 不覆盖，请人工检查"
    mv "${src}" "${dst}" || die "无法把 ${src} 移到 ${dst}"
    if [ -f "${dst}/node.toml" ]; then
        cp -p "${dst}/node.toml" "${dst}/node.toml.pre-migration"
        sed -i "s#${src}/#${dst}/#g; s#${src}\"#${dst}\"#g" "${dst}/node.toml"
    fi
    ln -s "${dst}" "${src}"
    d1="$("${dst}/bin/${BIN_NAME}" --config "${dst}/node.toml" identity 2>/dev/null | awk '/DID:/ { print $2; exit }' || true)"
    if [ -z "${d0}" ] || [ "${d0}" != "${d1}" ]; then
        rm -f "${src}"; mv "${dst}" "${src}"
        [ -f "${src}/node.toml.pre-migration" ] && mv "${src}/node.toml.pre-migration" "${src}/node.toml"
        die "迁移后 DID 对不上（前 ${d0:-?} / 后 ${d1:-?}），已原样搬回 ${src}；可用 LN_SERVICE_USER=root 保持旧方式"
    fi
    info "迁移完成，DID 不变：${d1}"
    LN_HOME="${dst}"; BIN_DIR="${LN_HOME}/bin"; BIN_PATH="${BIN_DIR}/${BIN_NAME}"
    CONFIG_PATH="${LN_HOME}/node.toml"; KEY_PATH="${LN_HOME}/node.key"; LOG_PATH="${LN_HOME}/node.log"
    PID_PATH="${LN_HOME}/node.pid"; CONSENT_PATH="${LN_HOME}/consent.json"
    MIGRATE_FROM=""; MIGRATED_FROM="${src}"
}

# 建服务用户、收紧属主与权限，并以该用户身份实测「读得到密钥、写得了数据目录」。
ensure_service_user() {
    service_user_mode || return 0
    if ! id -u "${SERVICE_USER}" >/dev/null 2>&1; then
        local nologin; nologin="$(command -v nologin || echo /usr/sbin/nologin)"
        info "创建系统用户 ${SERVICE_USER}（无登录 shell、无 home 目录内容）"
        useradd --system --user-group --home-dir "${LN_HOME%/*}" --no-create-home \
            --shell "${nologin}" "${SERVICE_USER}" || die "无法创建系统用户 ${SERVICE_USER}"
    fi
    case "${LN_HOME}" in "${LN_DATA_ROOT}"/*)
        mkdir -p "${LN_DATA_ROOT}"; chown "root:$(id -g "${SERVICE_USER}")" "${LN_DATA_ROOT}"; chmod 710 "${LN_DATA_ROOT}" ;;
    esac
    chown -R "${SERVICE_USER}:" "${LN_HOME}"
    chmod 700 "${LN_HOME}"
    [ -f "${KEY_PATH}" ] && chmod 600 "${KEY_PATH}"
    if ! setpriv --reuid="${SERVICE_USER}" --regid="${SERVICE_USER}" --init-groups \
            sh -c 'test -r "$1" && test -w "$2" && test -x "$3"' _ "${KEY_PATH}" "${LN_HOME}" "${BIN_PATH}" 2>/dev/null; then
        die "服务用户 ${SERVICE_USER} 读不到 ${KEY_PATH} 或写不了 ${LN_HOME}（上级目录不可进入？）。" \
            "换一个它能进入的 LN_HOME，或用 LN_SERVICE_USER=root 保持以 root 运行。"
    fi
}

# systemd 加固段（只在专用用户模式下写；root 模式保持与 deploy/ 一致）。
systemd_hardening() {
    service_user_mode || return 0
    local home_line="ProtectHome=yes" tmp_line="PrivateTmp=yes"
    case "${LN_HOME}" in /home/*|/root/*|/run/user/*) home_line="ProtectHome=no" ;; esac
    case "${LN_HOME}" in /tmp/*|/var/tmp/*) tmp_line="PrivateTmp=no" ;; esac
    cat <<EOF
# ---- 专用用户 + 加固（WP-04 #347）。ln-node 只需要：读写自己的数据目录、TCP/UDP、
# 读自己的 cgroup 上限（WP-03 #282）。其余一律收走。自动更新的二进制就在数据目录里，可写。
User=${SERVICE_USER}
Group=${SERVICE_USER}
UMask=0077
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=${LN_HOME}
${home_line}
${tmp_line}
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
CapabilityBoundingSet=
AmbientCapabilities=
SystemCallArchitectures=native
SystemCallFilter=@system-service
EOF
}

start_systemd() {
    # 不写 User=（与权威 deploy/libertynet-node.service 一致：以 root 跑）。
    # 以前写的是 User=${SUDO_USER:-root}：`sudo bash install.sh` 时服务以调用者身份跑，
    # 而身份/配置都是本脚本以 root 写的（node.key 0600、LN_HOME 常在 /root 下）⇒ 服务读不到
    # 自己的密钥，起不来，安装在 service 阶段失败。2026-12-10 GitHub ubuntu runner
    # `sudo` 实跑（linux-root-sd）实测：install.sh 退出 15，测试 21 条 FAIL。
    local unit="/etc/systemd/system/libertynet-node.service"
    ensure_service_user
    install_cli_entry || warn "写不了 ${CLI_ENTRY}：root 请用 ${ROOT_CLI}（不影响节点运行）。"
    info "安装 systemd 服务 → ${unit}（运行用户：${SERVICE_USER}）"
    cat > "${unit}" <<EOF
[Unit]
Description=LibertyNet Node
After=network-online.target
Wants=network-online.target
# 恢复次数有上限（WP-03 #285）：15 分钟内拉起超过 10 次就停手，unit 进入 failed，
# 由运维介入。节点自己还有一层更早的判定（连续 5 次未达稳定即 recovery_exhausted，
# 进程保持存活、不联网、只出 /metrics），这一层是它之前崩溃时的兜底。
StartLimitIntervalSec=900
StartLimitBurst=10

[Service]
Type=simple
# HOME 必须显式给。
#
# systemd 服务不经过 shell，不继承 HOME，工作目录是 /。配置里任何 \`~\` 都会解析
# 成与操作员 shell 不同的路径 —— 越南那台就是这样跑出了两个身份：服务用
# /.libertynet/node.key，而 \`ln-node identity\` 读 /root/.libertynet/node.key，
# 两边各自签名、各自注册，所有信号都是绿的（见 deploy/libertynet-node.service）。
Environment=HOME=${LN_HOME%/*}
WorkingDirectory=${LN_HOME%/*}
ExecStart=${BIN_PATH} start --auto-update --config ${CONFIG_PATH}
Restart=always
RestartSec=5
# 退出码 78 = 配置无法解析且没有 last-known-good（#303）：重启一万次也不会好，别重启。
RestartPreventExitStatus=78
Environment=RUST_LOG=info
# 资源所有者设定的上限（#282 / AT-011），由内核执行；LN_MEMORY_MAX / LN_CPU_QUOTA 可覆盖。
MemoryHigh=${LN_MEMORY_MAX}
MemoryMax=${LN_MEMORY_MAX}
CPUQuota=${LN_CPU_QUOTA}
TasksMax=4096
# 默认 1024 个文件描述符 = 拨号+入站+日志共用一千个位置。这台节点的目标是
# 三百万节点网络里的一员，1024 会在远早于 CPU 的地方先撞墙。
#
# 这一行原本只在 deploy/libertynet-node.service 里有。install.sh **会覆盖**
# 已存在的 unit，所以任何按部署文档配好的机器，只要跑一次 install.sh 升级，
# 就会被静默降回 1024 —— 升级本身是成功的，没有任何一处会报错。
LimitNOFILE=65536
$(systemd_hardening)

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable libertynet-node.service >/dev/null 2>&1 || true
    # `enable --now` 对**已经在跑**的服务什么都不做 —— 这正是升级路径上的坑。
    #
    # 越南那台实测（2026-08-18）：install.sh 把二进制换成 0.1.3、把 unit 重写好，
    # `enable --now` 看到服务 active 就直接返回，于是
    #
    #   /proc/<pid>/exe -> /root/.libertynet/bin/ln-node (deleted)
    #
    # 进程继续跑着已被删除的 0.1.1 inode，跑了五个小时。而命令行
    # `ln-node --version` 读的是磁盘上的新文件，回答 0.1.3 —— 升级脚本成功、
    # 服务 active、版本号是新的，**只有真正在跑的东西是旧的**。新 unit 里的
    # HOME / LimitNOFILE 同样没有生效。
    #
    # macOS 那条路径一直是对的（bootout + kickstart -k）；只有 systemd 这条
    # 少了重启。restart 对未运行的服务等价于 start，所以全新安装不受影响。
    #
    # 先 reset-failed：unit 带 StartLimitBurst=10 / 900 s（#285，防崩溃循环），而 systemd 把
    # **手动** restart 也算进这个次数。15 分钟内重跑安装/升级 10 次以上，restart 会被拒
    # （"start request repeated too quickly"），`set -e` 下安装器直接退 1、不出机读结果
    # —— WP-04 run_all 场景 11 在 linux-root-sd 上实测命中（K1 期望 16 实得 1）。
    # 安装是机主的明确操作，不是崩溃循环，所以清零计数再启动。
    systemctl reset-failed libertynet-node.service 2>/dev/null || true
    systemctl restart libertynet-node.service
    sleep 2
    if systemctl is-active --quiet libertynet-node.service; then
        info "节点服务已启动（systemd）。查看日志：journalctl -u libertynet-node -f"
    else
        die "服务启动失败，请查看：journalctl -u libertynet-node -e"
    fi
}

# macOS：安装用户级 launchd LaunchAgent（无需 sudo；关闭终端后仍运行，
# 且重新登录/重启后自动拉起）。日志写入 ${LOG_PATH}。
start_launchd() {
    local label="ai.libertynet.node"
    local plist_dir="${HOME}/Library/LaunchAgents"
    local plist="${plist_dir}/${label}.plist"
    mkdir -p "${plist_dir}"

    info "安装 launchd 守护 → ${plist}"
    cat > "${plist}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${label}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_PATH}</string>
        <string>start</string>
        <string>--auto-update</string>
        <string>--config</string>
        <string>${CONFIG_PATH}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <!-- 崩溃后至少隔 30 秒再拉起（launchd 没有 StartLimitBurst；有限次数由节点自己的
         recovery_exhausted 判定兜住，见 WP-03 #285）。 -->
    <key>ThrottleInterval</key>
    <integer>30</integer>
    <!-- macOS 不对 RSS 做硬上限；内存上限只能由节点的 [policy] max_memory_mb 软执行
         （到 90% 停止接新活）。CPU 让位给前台：后台进程类型 + nice 10。 -->
    <key>ProcessType</key>
    <string>Background</string>
    <key>Nice</key>
    <integer>10</integer>
    <key>StandardOutPath</key>
    <string>${LOG_PATH}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>RUST_LOG</key>
        <string>${RUST_LOG:-info}</string>
    </dict>
</dict>
</plist>
EOF

    # 先卸载旧实例（若有），再加载。优先用新式 bootstrap/bootout，
    # 失败回退到经典 load/unload -w（兼容旧版 macOS）。
    local uid domain
    uid="$(id -u)"
    domain="gui/${uid}"
    launchctl bootout "${domain}/${label}" 2>/dev/null || true
    launchctl unload -w "${plist}" 2>/dev/null || true
    if launchctl bootstrap "${domain}" "${plist}" 2>/dev/null \
        || launchctl load -w "${plist}" 2>/dev/null; then
        launchctl kickstart -k "${domain}/${label}" 2>/dev/null || true
        sleep 2
        if launchctl print "${domain}/${label}" >/dev/null 2>&1 \
            || pgrep -f "${BIN_PATH} start" >/dev/null 2>&1; then
            info "节点守护已启动（launchd）。日志：tail -f ${LOG_PATH}"
            info "停止：launchctl bootout ${domain}/${label}"
            return 0
        fi
    fi
    warn "launchd 加载失败，回退到 nohup 后台运行"
    SERVICE_MODE="background"
    start_background
}

# 通用回退：后台运行（非 root Linux / launchd 不可用时）
start_background() {
    # 若已有存活进程，先停掉，避免重复启动
    if [ -f "${PID_PATH}" ] && kill -0 "$(cat "${PID_PATH}")" 2>/dev/null; then
        info "停止已有节点进程（PID $(cat "${PID_PATH}")）"
        kill "$(cat "${PID_PATH}")" 2>/dev/null || true
        sleep 1
    fi
    info "后台启动节点，日志：${LOG_PATH}"
    # 3>&-：--json 时 fd 3 是调用方的 stdout（emit_json 写它）。守护进程若继承它，调用方的管道永远
    # 等不到 EOF —— 程序化读结果会卡死（#372-1，WP-06 AT-006 实测：/proc/<daemon>/fd/3 指向调用方输出）。
    # </dev/null 同理：不占调用方的 stdin。
    RUST_LOG="${RUST_LOG:-info}" nohup \
        "${BIN_PATH}" start --auto-update --config "${CONFIG_PATH}" \
        >"${LOG_PATH}" 2>&1 </dev/null 3>&- &
    echo $! > "${PID_PATH}"
    sleep 2
    if kill -0 "$(cat "${PID_PATH}")" 2>/dev/null; then
        info "节点已在后台运行（PID $(cat "${PID_PATH}")）。跟踪日志：tail -f ${LOG_PATH}"
    else
        err "节点进程未能保持运行，最近日志："
        tail -n 20 "${LOG_PATH}" 2>/dev/null || true
        die "启动失败"
    fi
}

# =================================================================
# 算力 provider —— 这台机器能不能挣到 Credits，由这一段决定
# =================================================================
#
# 为什么这一段必须存在。
#
# `ln-node` 是**网络节点**：它注册、心跳、做中继。协调器派发的算力任务不发给它，
# 账本（`credit_ledger`）的收款方也从来不是它的 DID —— 收款方是**算力 provider**
# （`ln-coordination-node`）的 DID。协调器挑人只认注册中心里的一条能力串：
# `compute-batch-deterministic`。`ln-node` 从不公布这条能力
# （默认能力是 `relay`，见 `ln-config`），所以：
#
#   只装 ln-node ⇒ 注册成功、心跳新鲜、doctor 全绿、**收入永远是 0**。
#
# 2026-11-20 在一台刚用线上 install.sh 装好的 macOS 上实测：`ln-node doctor` 说
# 「registered, fresh … and in the dispatch pool」，`ln-node earnings` 说
# 「预计产出 15–20 测试 Credits/日」，而这台机器既没有公布那条能力、也没有任何
# 进程监听 provider 端口 4450 —— 它一个 Credit 都挣不到，而且屏幕上没有一个字
# 说出这件事。那一次之前，这个脚本是外部运营者的唯一入口。
#
# 为什么是下载 earn.sh 而不是在这里重写一遍 provider 安装。
#
# provider 那一半（产物 sha256、身份、价格、systemd 单元、防火墙、注册、验收）
# 已经在 `earn.sh` 里，并且在一台真实的德国 VPS 上端到端验收过
# （1 步 / 82 秒 / exit 0 → credit_ledger seq=75）。抄一份进来就是把同一个机制
# 劈成两半放在两个仓里，两半各自漂移，而漂移的那一天没有任何检查会红。
# 所以这里**调它**，并把它的 sha256 钉死在下面。
#
# 钉死的后果是：earn.sh 改了而这里没跟上 ⇒ 这一步停下并说清楚，不是静默装一个
# 来历不明的脚本。这与 `docs/ops/provisioning/deploy-node.sh` 钉死 install.sh 的
# 做法一致，是故意的。

# 算一个文件的 sha256，小写十六进制；本机两种工具都没有就打印空串。
# （上面 download_prebuilt 里是同样的 sha256sum/shasum 两分支；这里抽出来是因为
#  这一段要在 root 下执行一个下载来的脚本，校验不能是"尽力而为"。）
sha256_of() {
    local out
    if need sha256sum; then
        out="$(sha256sum "$1" | awk '{print $1}')"
    elif need shasum; then
        out="$(shasum -a 256 "$1" | awk '{print $1}')"
    else
        return 0
    fi
    printf '%s' "${out}" | tr 'A-F' 'a-f'
}

EARN_URL="${LN_EARN_URL:-https://libertynet.ai/earn.sh}"
# 2026-11-21 重钉：earn.sh 修掉了收尾摘要里那两句假话（「Operator 钱包 未装网络
# 节点」和一条指向不存在文件的 `operator --create`），见 LibertyNet-hq
# `docs/ops/INSTALL-SH-THREE-ITEMS-2026-11-21.md` 件 3。与 LibertyNet-hq
# `docs/ops/provisioning/earn.sh`（origin/main）逐字节相同。
#
# **这个值和线上 earn.sh 必须同时换。** 先发 earn.sh、再发 install.sh，两次之间
# 有一个几秒的窗口，窗口里这一步会停下并说清楚（不会静默装一个没校验的脚本）。
# 2026-11-21 第三次重钉：genesis #693（earn.sh 在单字节 locale 里第 1 步就死）
# 06:30Z 合并并部署，但**没有回来重钉这个值** ⇒ 从那一刻起线上这条一键命令在
# provider 那一步必然停住（摘要闸是 fail-closed 的，它说的是实话：线上 earn.sh
# 不是我钉的那一份）。07:35Z 实测线上 earn.sh = 33bfa9d2…，这里钉的是
# 1e351e71…（#218 那一版）。
#
# 2026-11-21 第四次重钉：线上 earn.sh 已经是 204158b5…（与 genesis origin/main 的
# `docs/ops/provisioning/earn.sh` 以及线上 `earn.sh.sha256` 三处逐字节一致），
# 而这里钉的还是 33bfa9d2… ⇒ 线上这条一键命令在 provider 那一步必然停住。
# 值的链条到此是四个：1e351e71 → 33bfa9d2 → 204158b5，每一次都是改了 earn.sh 没回来重钉。
#
# **这一次加了闸，不再只靠人记得。** genesis
# `code/portal-daemon/tests/install_pin_matches_live_earn.rs`：线上 install.sh 钉的值
# 与仓里 earn.sh 的 sha256 对不上就红。放在 genesis 是因为 earn.sh 住在那里，
# 而且那个仓的 `ci/libertynet`（ci-wdc2 自建）是**实测在跑**的；那 20 个
# GitHub Actions workflow 一个检查都没产出，闸放进去等于又造一道永远不响的闸。
#
# **改 earn.sh 的人必须回来改这一行。** 顺序只能是：先发 earn.sh，再钉 install.sh
# 并发出去 —— 中间那一小段时间里这一步会停下来并说出原因，那是对的；坏的是
# 像这次一样让那段时间变成一个小时。
# 第五次重钉（2026-11-22）：earn.sh 加了自动传 --reverse-connect，内容变了所以摘要变了。
# 这一次是和 earn.sh、earn.sh.sha256、以及新的 macos-arm64 产物在**同一次**上线里
# 一起换的（staging 目录 + 逐个 mv），所以上面那段说的「中间那一小段时间」压到了毫秒级。
# 第六次重钉（2026-11-22）：linux-aarch64 产物换成带 --reverse-connect 的那一版
# （线上那个是 a060853 的，0 处 --reverse-connect —— earn.sh 会把参数传给它而它
# 只是静默忽略）。同一次上线换四样：产物、产物 sidecar、earn.sh、earn.sh.sha256。
# 第七次重钉（2026-11-22）：earn.sh 修了 macOS 侧的假阳性（bootstrap 失败照样打印
# 「ok provider 在跑」，而「文件换了而进程还是旧的」在 macOS 上一直没有判据）。
# 第八次重钉（2026-12-10，WP-04 #293）：HQ 的 earn.sh 在 11-24（#711）、11-26（#692）又改了两次，
# 线上 earn.sh 与线上 install.sh 都已是 bcfec166…，**只有这里还停在 5cf1e41b…** ——
# 即线上的那份 install.sh 是在仓外手工重钉的，main 没跟上（链条又断了一次）。
# 实测三处一致：线上 https://libertynet.ai/earn.sh、HQ main docs/ops/provisioning/earn.sh、
# 线上 install.sh 的钉值，全是 bcfec166…。注意线上 earn.sh.sha256 边车文件仍写着旧的
# 5cf1e41b…（边车没随 earn.sh 一起换），那是镜像侧的另一处漂移，见 #293。
# 防再断：scripts/test/11_installer_consistency_test.sh 把这一行与线上 earn.sh 比对，不符即红。
EARN_SHA256="${LN_EARN_SHA256:-bcfec1660018e083b39a4a6e69608735736ba640c238515b229979c17ce206ec}"

# 有官方 provider 产物的平台。2026-11-21 起有三个：`libertynet.ai/releases/provider/`
# 下的 `ln-coordination-node-{linux-x86_64,macos-x86_64,macos-arm64}`。
#
# **这张表只许在产物真发出去之后才改。** 它决定脚本是去装 provider 还是说实话；
# 多写一个 slug，运营者就会在一个 404 上失败，而不是读到「这台机器挣不到钱」。
# linux-aarch64（ARM 服务器 / 树莓派）还没有产物，故意不在表里。
PROVIDER_SLUGS="linux-x86_64 macos-x86_64 macos-arm64"

provider_supported() {
    local slug s
    slug="${PLATFORM}-${ARCH}"
    for s in ${PROVIDER_SLUGS}; do
        [ "${s}" = "${slug}" ] && return 0
    done
    return 1
}

# 这台机器挣不到钱时说的那段话。它故意很长、很直白：这是运营者唯一会读到的
# 地方，而「什么都不说」正是之前的行为。
cannot_earn_notice() {
    # $1 = 为什么
    printf '\n%b━━━ 这台机器现在挣不到 Credits ━━━%b\n' "${C_Y}" "${C_0}"
    printf '  原因：%s\n' "$1"
    printf '  网络节点（ln-node）做的是入网与中继，它**本身不产生收入**。\n'
    printf '  账本的收款方是算力 provider（ln-coordination-node）的 DID，\n'
    printf '  而协调器只把任务派给在注册中心公布 %s 的节点。\n' "compute-batch-deterministic"
    printf '  你这台机器公布的不是这条能力，所以它会一直是 0 —— 不是还没开始，是不会开始。\n'
    printf '\n  要挣钱：在一台有 provider 产物的机器上跑（现在是 %s）\n' "${PROVIDER_SLUGS}"
    printf '    Linux： %bcurl -fsSL %s | sudo bash%b\n' "${C_B}" "${EARN_URL}" "${C_0}"
    printf '    macOS： %bcurl -fsSL %s | bash%b   ← 不要 sudo\n' "${C_B}" "${EARN_URL}" "${C_0}"
    printf '  它会装齐网络节点 + 算力 provider，并在屏幕上把验收结果打出来。\n'
    printf '%b━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%b\n' "${C_Y}" "${C_0}"
}

# 装 provider。装不了就说清楚为什么，**不**让安装失败 —— 一台只能做中继的机器
# 仍然是一台有用的节点，而它已经装好了。
install_provider() {
    local tmp script

    if [ "${LN_SKIP_PROVIDER:-0}" = "1" ]; then
        warn "LN_SKIP_PROVIDER=1，跳过算力 provider。"
        cannot_earn_notice "你自己要求跳过 provider（LN_SKIP_PROVIDER=1）"
        return 0
    fi

    if ! provider_supported; then
        cannot_earn_notice "官方算力 provider 产物目前有 ${PROVIDER_SLUGS}，这台是 ${PLATFORM}-${ARCH}"
        return 0
    fi

    # root 的要求**按平台**不同，和 earn.sh 里那一段必须一致：
    #   Linux：要 root（/usr/local/bin + systemd 系统单元）
    #   macOS：**不要** root（$HOME/.libertynet + 用户域 LaunchAgent）
    # 这里如果照旧一律要 root，Mac 上就会出现「产物明明有了，脚本还是说挣不到钱」。
    if [ "${PLATFORM}" = "linux" ] && [ "$(id -u)" != "0" ]; then
        cannot_earn_notice "Linux 上装 provider 要 root（它要写 /usr/local/bin 和 systemd 单元），现在不是 root"
        return 0
    fi
    if [ "${PLATFORM}" = "macos" ] && [ "$(id -u)" = "0" ]; then
        cannot_earn_notice "macOS 上装 provider 不能用 sudo（它要装进你自己的 \$HOME 和用户域 LaunchAgent），现在是 root"
        return 0
    fi

    # 测试用的干跑开关。到这里为止，所有「要不要装」的判断都已经做完了，下面是
    # 真下载、真以 root 跑一个脚本 —— 那两件事没法在 CI 里断言。有了这一行，
    # 「macOS arm64 这台机器应当去装 provider」才能被一条测试钉住；没有它，
    # 那条判断就只能靠人读代码，而它正是 2026-11-20 装完挣不到钱的那个判断。
    if [ "${LN_PROVIDER_DRY_RUN:-0}" = "1" ]; then
        printf 'DRY_RUN would install provider for %s-%s\n' "${PLATFORM}" "${ARCH}"
        return 0
    fi

    info "装算力 provider —— 这一步决定这台机器能不能挣到 Credits"
    tmp="$(mktemp -d)"
    script="${tmp}/earn.sh"

    if ! download_with_retry "${EARN_URL}" "${script}"; then
        rm -rf "${tmp}"
        warn "取不到 ${EARN_URL}。"
        cannot_earn_notice "下载 earn.sh 失败（网络问题，不是你这台机器不行）"
        return 0
    fi

    # 校验。对不上就停在这里，绝不执行 —— 这一步是要以 root 跑一个下载来的脚本。
    local got
    got="$(sha256_of "${script}")"
    if [ -z "${got}" ]; then
        rm -rf "${tmp}"
        warn "本机没有可用的 sha256 工具，无法校验 earn.sh —— 不执行未校验的脚本。"
        cannot_earn_notice "无法校验 earn.sh 的 sha256（缺 sha256sum / shasum）"
        return 0
    fi
    if [ "${got}" != "${EARN_SHA256}" ]; then
        rm -rf "${tmp}"
        err "earn.sh 校验失败：期望 ${EARN_SHA256}"
        err "                实得 ${got}"
        err "**没有执行它。** 要么 earn.sh 更新了而这个脚本还没跟上，要么文件被动过。"
        cannot_earn_notice "earn.sh 的 sha256 与钉死的值不符，已拒绝执行"
        return 0
    fi

    # 让 ln-node 出现在 PATH 上。（历史：2026-11-20 加这一行时的说法是「它让
    # earn.sh 的 `-x "$NODE_BIN"` 为真，但 `NODE_CONFIG` 仍写死在
    # /etc/libertynet/node.toml，所以摘要里那两句假话还在」。那个说法在 2026-11-21
    # 之后**不再成立** —— earn.sh 现在自己按实际存在的布局找 bin+config
    # （`resolve_node_layout`），不依赖这座桥。所以这一行今天只剩「让运营者能直接
    # 敲 ln-node」这一个作用，不要再把它当成摘要正确性的前提。）
    if ! root_cli_wanted && [ -x "${BIN_PATH}" ] && [ ! -e /usr/local/bin/"${BIN_NAME}" ]; then
        ln -sf "${BIN_PATH}" /usr/local/bin/"${BIN_NAME}" 2>/dev/null \
            || warn "没能把 ${BIN_NAME} 链到 /usr/local/bin（不影响挣钱，只影响下面那几行字准不准）。"
    fi

    # earn.sh 以 root 执行 LN_NODE_BIN：给它 root 属主的那一份。
    local node_bin="${BIN_PATH}"
    if root_cli_wanted; then node_bin="${ROOT_CLI}"; fi

    # `LN_SKIP_NODE=1`：网络节点这一半上面已经装完了，earn.sh 只需要装 provider
    # 那一半（它自己支持这个开关）。LN_ADVERTISE / LN_PRICE / LN_REGION / LN_CELL
    # 由运营者透传，这里不替他猜。
    # LN_HOME / LN_NODE_BIN / LN_NODE_CONFIG 透传：earn.sh 的默认值是 Linux 系统路径
    # （/usr/local/bin + /etc/libertynet），而这个脚本把节点装在 ${LN_HOME} 下。不传的话
    # earn.sh 在 Mac 上会把 provider 装到另一套路径去，并且在最后一段把一台正在跑的
    # 节点报成「没装 / 读不出」—— 2026-11-20 真机实测到的那两句假话。
    if LN_HOME="${LN_HOME}" LN_NODE_BIN="${node_bin}" LN_NODE_CONFIG="${CONFIG_PATH}" \
       LN_SKIP_NODE=1 bash "${script}" 3>&- </dev/null; then
        rm -rf "${tmp}"
        # 别用现在时。打印这一行的那一刻，协调器**还不知道**这台机器存在 ——
        # 它每 120 秒才重读一次注册中心（2026-11-21 07:22Z 线上日志实测就是
        # 整 120 秒一行 `fleet discovered from registry`；11-20 实测注册到进
        # 候选池 111 秒，上界就是那个周期）。而同一次安装里 earn.sh 的收尾段
        # 早就说的是将来时加等待时间 —— 两份脚本对同一件事给两个强度不同的
        # 承诺，用户只会记住更强的那个，然后在 4 分钟内以为装坏了。
        info "算力 provider 已装好并注册到注册中心。"
        info "协调器每 120 秒重读一次注册中心 —— 最多 4 分钟后这台机器才进候选池。"
        PROVIDER_INSTALLED=1
        return 0
    fi

    rm -rf "${tmp}"
    warn "earn.sh 没有走完（它自己已经在上面说了是哪一步）。"
    cannot_earn_notice "provider 安装没有走完，见上面 earn.sh 自己打印的那一段"
    return 0
}

start_service() {
    SERVICE_MODE="$(planned_service_mode)"
    case "${SERVICE_MODE}" in
        systemd)
            start_systemd; AUTOSTART="true" ;;
        launchd)
            start_launchd
            [ "${SERVICE_MODE}" = "launchd" ] && AUTOSTART="true" ;;
        *)
            if [ "${PLATFORM}" = "linux" ] && [ "$(id -u)" = "0" ] && need systemctl; then
                # #294：有 systemctl 但 systemd 不是本次启动的 init（容器 / WSL1 / 精简 VPS）。
                # 写 unit 只会让 daemon-reload 失败、整次安装判死；改为后台进程并说实话。
                warn "检测到 systemctl，但 systemd 没有在运行（${LN_SYSTEMD_RUN_DIR} 不存在）。"
                warn "改为后台进程运行；**重启后不会自动拉起**。在容器里请改用官方镜像，"
                warn "或在宿主的进程管理器里配置：${BIN_PATH} start --config ${CONFIG_PATH}"
            fi
            start_background; AUTOSTART="false" ;;
    esac
}

# =================================================================
# 装完之后真去查一次：这台机器到底连上没有
# =================================================================
# 以前装完只打印一句「注册中心：<地址>」就结束——地址写得再漂亮，节点有没有
# 真的注册上去没人知道。真机上曾经连续 3400+ 次注册失败而安装脚本一声不吭。
# 这里不猜、不写「应该能连」：真发两个 HTTP 请求，按实际结果说话。
#
# 判定分三档，措辞对应真实状态：
#   1) 注册中心不认发现协议 → 地址配错了，明确说是哪一步坏的
#   2) 认协议，但注册表里查不到本机 DID → 明确说「没注册上」并给出排查命令
#   3) 查得到 → 才说连上了
verify_registration() {
    local peers_body did found=0 i

    printf '\n%b验证连接（真发请求，不是估计）：%b\n' "${C_B}" "${C_0}"

    # 第 1 步：这个地址到底认不认发现协议。registry 对 GET /api/v1/peers
    # 必须回 {"ok":true,...} 信封；回别的（404 / HTML / 连不上）都说明这个
    # 地址上没有节点要找的那个服务。
    peers_body="$(curl -fsS -m 15 "${REGISTRY}/api/v1/peers" 2>/dev/null || true)"
    case "${peers_body}" in
        *'"ok"'*'true'*)
            info "注册中心可达，且认识发现协议：${REGISTRY}"
            ;;
        "")
            err "连不上注册中心 ${REGISTRY}（GET /api/v1/peers 无响应）。"
            err "节点已装好并在后台运行，但它现在无法向网络announce自己。"
            err "排查：curl -v ${REGISTRY}/api/v1/peers"
            return 1
            ;;
        *)
            err "${REGISTRY} 有响应，但不是发现协议的应答——这个地址上没有节点要找的服务。"
            err "收到：$(printf '%s' "${peers_body}" | head -c 120)"
            err "用 LN_REGISTRY=<正确地址> 重装，或见 REGISTRY.md。"
            return 1
            ;;
    esac

    # 第 2 步：本机 DID 到底有没有落进注册表。守护进程刚起来，给它最多 45 秒。
    did="$(run_node --config "${CONFIG_PATH}" identity 2>/dev/null \
        | awk '/DID:/ { print $2; exit }')"
    if [ -z "${did}" ]; then
        warn "读不到本机 DID，跳过注册确认（ln-node identity 无输出）。"
        return 1
    fi
    printf "  本机 DID： %s\n" "${did}"

    # 最多 ~30 秒。干净机器上实测 2 秒内就能查到；给到 30 秒是留给慢机器，
    # 再长就变成让用户干等（安装脚本不该阻塞几分钟）。
    i=0
    while [ "${i}" -lt 10 ]; do
        if curl -fsS -m 5 "${REGISTRY}/nodes" 2>/dev/null | grep -qF "${did}"; then
            found=1
            break
        fi
        i=$((i + 1))
        sleep 3
    done

    if [ "${found}" = "1" ]; then
        info "已确认：本机 DID 出现在注册表里，注册成功。"
    else
        err "注册未成功：30 秒内注册表 ${REGISTRY}/nodes 查不到本机 DID。"
        err "节点在跑，但网络上看不到它。看失败原因："
        err "  grep 'discovery registration failed' ${LOG_PATH} | tail -3"
        return 1
    fi

    # 已知的两个缺口——如实说，别让人以为"注册成功=已经在联网干活"。
    # 详见 REGISTRY.md。
    if printf '%s' "${peers_body}" | tr -d ' ' | grep -q '"data":\[\]'; then
        warn "对等发现（peer discovery）目前是空的：注册中心的 GET /api/v1/peers"
        warn "固定返回空列表，所以本机现在发现不到任何对端。这是已知未接通项"
        warn "（not_yet_wired），不是你这次安装的问题。"
    fi
    warn "重启后若本机监听地址变了，重新注册会被拒（发现注册尚未签名）。"
    warn "两项均见 REGISTRY.md「未接通」一节。"
    return 0
}

# =================================================================
# 安装失败最小清理（事务式思路的最小版；绝不动身份/密钥/配置）
# =================================================================
# 安装未走到最后一步就退出时，清掉本次留下的半成品（损坏的二进制、我们刚建的
# 空目录），但**绝不**删除已有的 Node DID / 密钥 / 配置——身份永远优先保留。
INSTALL_OK=0
FRESH_INSTALL=0
on_install_exit() {
    local rc=$?
    if [ "${INSTALL_OK}" = "1" ]; then
        return 0
    fi
    warn "安装未完成（退出码 ${rc}），正在做最小清理……"
    # 只删“跑不起来”的损坏二进制，避免误删已装好的旧版本。
    if [ -f "${BIN_PATH}" ] && ! run_node --help >/dev/null 2>&1; then
        rm -f "${BIN_PATH}" && warn "已删除损坏的二进制：${BIN_PATH}"
    fi
    # 仅当本次是全新安装、且尚未生成身份时，才清掉我们刚建的空壳目录
    # （rmdir 只删空目录：若已写入 node.toml/密钥则会失败并保留，符合预期）。
    if [ "${FRESH_INSTALL}" = "1" ] && [ ! -f "${KEY_PATH}" ]; then
        rmdir "${BIN_DIR}" 2>/dev/null || true
        rmdir "${LN_HOME}" 2>/dev/null || true
    fi
    err "安装未完成——你的身份与配置未受影响。"
    err "网络恢复后重新运行安装命令即可继续（幂等，不会重复创建身份）。"
    emit_install_result "${rc}"
}

# 安装结果（schema ln.install.result/v1）。成功、失败都发且只发一行。
RESULT_EMITTED=0
emit_install_result() {
    local rc="$1" ok did="" ver=""
    [ "${RESULT_EMITTED}" = "1" ] && return 0
    RESULT_EMITTED=1
    [ "${rc}" = "0" ] && ok=true || ok=false
    if [ -x "${BIN_PATH}" ] && [ -f "${CONFIG_PATH}" ]; then
        did="$(run_node --config "${CONFIG_PATH}" identity 2>/dev/null | awk '/DID:/ { print $2; exit }' || true)"
        ver="$(run_node --version 2>/dev/null | head -1 || true)"
    fi
    local ready=false
    [ "${rc}" = "0" ] && [ "${REGISTERED}" = "yes" ] && ready=true
    emit_json "$(printf '{"schema":"ln.install.result/v%s","ok":%s,"exit_code":%s,"stage":%s,"error":%s,"node_did":%s,"version":%s,"operator":%s,"service_mode":%s,"service_user":%s,"migrated_from":%s,"signature":{"policy":%s,"state":%s},"autostart":%s,"registered":%s,"ready":%s,"provider":%s,"consent":{"source":%s,"relay":%s,"inbound":%s,"compute":%s},"paths":{"binary":%s,"config":%s,"log":%s,"consent":%s},"timing":%s,"environment":%s,"next_actions":%s}' \
        "${INSTALLER_SCHEMA_VERSION}" "${ok}" "${rc}" "$(json_str "${STAGE}")" "$(json_str "${LAST_ERR}")" \
        "$(json_str "${did}")" "$(json_str "${ver}")" "$(json_str "${OPERATOR_STATE}")" \
        "$(json_str "${SERVICE_MODE}")" \
        "$( [ "${SERVICE_MODE}" = "systemd" ] && json_str "${SERVICE_USER}" || echo null )" \
        "$( [ -n "${MIGRATED_FROM}" ] && json_str "${MIGRATED_FROM}" || echo null )" \
        "$(json_str "${SIG_POLICY}")" "$(json_str "${SIG_STATE}")" \
        "${AUTOSTART}" "$(json_bool "${REGISTERED}")" "${ready}" \
        "$(json_str "${PROVIDER_STATE}")" \
        "$(json_str "${CONSENT_SOURCE}")" "$(json_bool "${CONSENT_RELAY}")" "$(json_bool "${CONSENT_INBOUND}")" "$(json_bool "${CONSENT_COMPUTE}")" \
        "$(json_str "${BIN_PATH}")" "$(json_str "${CONFIG_PATH}")" "$(json_str "${LOG_PATH}")" "$(json_str "${CONSENT_PATH}")" \
        "$(timing_json)" "$(env_json)" \
        "$(next_actions_json "${rc}")")"
}

next_actions_json() {
    local rc="$1" out="" sep=""
    add() { out="${out}${sep}$(json_str "$1")"; sep=","; }
    if [ "${rc}" != "0" ]; then
        add "fix the error above and re-run the same command (idempotent; identity is kept)"
    else
        [ "${OPERATOR_STATE}" = "unbound" ] && add "ln-node bind  # one-time bind code, approve in Operator Console; or re-run with --operator-did"
        [ "${OPERATOR_STATE}" = "declared" ] && add "ln-node bind  # operator only declared locally; registry ownership needs the Operator to approve the one-time bind code in Operator Console"
        [ "${REGISTERED}" != "yes" ] && add "install.sh --status --json  # registration not confirmed yet"
        [ "${AUTOSTART}" = "false" ] && add "configure your process manager to run: ${BIN_PATH} start --config ${CONFIG_PATH}"
        [ "${CONSENT_COMPUTE}" != "yes" ] && [ "${CONSENT_RELAY}" != "yes" ] && add "re-run with --consent all to contribute resources (currently outbound-only)"
    fi
    printf '[%s]' "${out}"
}

# =================================================================
# 只读：部署前检查（Ch.22 Capability Discovery + Deployment Preflight）
# =================================================================
# 不下载、不写盘、不起进程。只回答「这台机器现在能不能装、装上会是什么形态」。
run_preflight() {
    local os arch plat="" slug problems="" warnings="" sep="" wsep="" ok=true
    local registry_reachable=false invite_required=null latest="" prebuilt=false
    prob() { problems="${problems}${sep}$(json_str "$1")"; sep=","; ok=false; }
    wpush() { warnings="${warnings}${wsep}$(json_str "$1")"; wsep=","; }
    os="$(uname -s)"; arch="$(uname -m)"
    case "${arch}" in x86_64|amd64) arch=x86_64 ;; arm64|aarch64) arch=arm64 ;; *) prob "unsupported cpu architecture: ${arch}" ;; esac
    case "${os}" in Linux) plat=linux ;; Darwin) plat=macos ;; *) prob "unsupported os: ${os}" ;; esac
    PLATFORM="${plat}"; ARCH="${arch}"
    slug="${plat}-${arch}"
    if has_prebuilt "${slug}"; then prebuilt=true
    elif ! need cargo; then prob "no prebuilt artifact for ${slug} and no Rust toolchain (cargo) to build from source"
    fi
    need curl || prob "curl is missing"
    if [ "${plat}" = "linux" ] && [ "${prebuilt}" = "true" ] && ! need ldd; then
        prob "ldd missing: libc is probably not glibc; official linux artifacts need glibc"
    fi
    if need curl; then
        latest="$(curl -fsSL --connect-timeout 10 -m 20 "${DL_BASE}/latest.txt" 2>/dev/null | tr -d ' \t\r\n' || true)"
        if [ "${VERSION}" = "latest" ] && [ -z "${latest}" ]; then prob "cannot resolve latest release from ${DL_BASE}/latest.txt"; fi
        if curl -fsS -m 15 "${REGISTRY}/api/v1/peers" 2>/dev/null | grep -q '"ok"'; then registry_reachable=true
        else wpush "registry ${REGISTRY} not reachable or not speaking the discovery protocol"
        fi
        case "$(curl -fsS -m 15 "${REGISTRY}/api/v1/admission" 2>/dev/null | tr -d ' \n' || true)" in
            *'"invite_required":true'*)  invite_required=true
                [ -n "${INVITE}" ] || prob "registry is invite-only and no --invite was given" ;;
            *'"invite_required":false'*) invite_required=false ;;
        esac
    fi
    local mode; mode="$(planned_service_mode)"
    if [ "${plat}" = "linux" ] && [ "$(id -u)" = "0" ] && need systemctl && ! systemd_running; then
        wpush "systemctl present but systemd is not running: will run as a background process without autostart"
    fi
    local bound=false
    grep -q '^operator_did' "${CONFIG_PATH}" 2>/dev/null && bound=true
    [ "${bound}" = "false" ] && [ -z "${OPERATOR_DID_ARG}" ] && wpush "no operator bound and no --operator-did: node will be installed unbound (use ln-node bind later)"
    [ -z "${CONSENT_RELAY}" ] && [ ! -f "${CONFIG_PATH}" ] && wpush "no --consent given: node will not contribute resources (outbound-only)"
    local tty=false; tty_available && tty=true
    emit_json "$(printf '{"schema":"ln.install.preflight/v%s","ok":%s,"platform":%s,"arch":%s,"prebuilt":%s,"latest_release":%s,"requested_version":%s,"root":%s,"systemd_running":%s,"service_mode":%s,"tty":%s,"existing":{"binary":%s,"config":%s,"identity":%s,"operator_bound":%s},"registry":%s,"registry_reachable":%s,"invite_required":%s,"problems":[%s],"warnings":[%s]}' \
        "${INSTALLER_SCHEMA_VERSION}" "${ok}" "$(json_str "${plat}")" "$(json_str "${arch}")" "${prebuilt}" \
        "$(json_str "${latest}")" "$(json_str "${VERSION}")" \
        "$( [ "$(id -u)" = "0" ] && echo true || echo false )" "$(systemd_running && echo true || echo false)" \
        "$(json_str "${mode}")" "${tty}" \
        "$( [ -x "${BIN_PATH}" ] && echo true || echo false )" "$( [ -f "${CONFIG_PATH}" ] && echo true || echo false )" \
        "$( [ -f "${KEY_PATH}" ] && echo true || echo false )" "${bound}" \
        "$(json_str "${REGISTRY}")" "${registry_reachable}" "${invite_required}" "${problems}" "${warnings}")"
    if [ "${JSON_MODE}" != "1" ]; then
        printf 'preflight: %s  platform=%s-%s prebuilt=%s service_mode=%s registry_reachable=%s invite_required=%s\n' \
            "$( [ "${ok}" = "true" ] && echo OK || echo NOT_READY )" "${plat}" "${arch}" "${prebuilt}" "${mode}" "${registry_reachable}" "${invite_required}"
        [ -n "${problems}" ] && printf '  problems: [%s]\n' "${problems}"
        [ -n "${warnings}" ] && printf '  warnings: [%s]\n' "${warnings}"
    fi
    [ "${ok}" = "true" ] && return 0 || return 10
}

# kill -0 对僵尸进程也返回成功（init 还没收尸时）——那不是「在跑」。
pid_alive() {
    local pid="$1" st
    [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null || return 1
    st="$(ps -o stat= -p "${pid}" 2>/dev/null | tr -d ' ')"
    case "${st}" in Z*|"") return 1 ;; esac
    return 0
}

# =================================================================
# 只读：运行状态（Ch.22 Health / Diagnose，映射既有接口，不新增权威）
# =================================================================
# 数据全部来自既有来源：ln-node --version / identity、服务管理器、
# 节点自己的 /healthz（ln-metrics）、注册中心 /nodes。
# ver_cmp A B → 打印 -1 / 0 / 1（按数字比 major.minor.patch，忽略 v 前缀与 -后缀；
# 不用 sort -V：macOS 自带 sort 没有 -V）
ver_cmp() {
    awk -v a="$1" -v b="$2" 'function n(v,o,  x,i){sub(/^v/,"",v);sub(/[-+ ].*/,"",v);split(v,x,".");for(i=1;i<=3;i++)o[i]=x[i]+0}
        BEGIN{n(a,A);n(b,B);for(i=1;i<=3;i++){if(A[i]<B[i]){print -1;exit}if(A[i]>B[i]){print 1;exit}}print 0}'
}
# support_state <版本> → 打印 "<state> <min_supported>"；state ∈ supported|deprecated|unsupported|unknown
support_state() {
    local v="$1" pol min
    pol="$(curl -fsSL -m 10 "${SUPPORT_POLICY_URL}" 2>/dev/null | tr -d '\n')" || pol=""
    min="$(printf '%s' "${pol}" | sed -nE 's/.*"min_supported"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p')"
    if [ -z "${v}" ] || [ -z "${min}" ]; then printf 'unknown %s' "${min:--}"; return; fi
    if [ "$(ver_cmp "${v}" "${min}")" = "-1" ]; then printf 'unsupported %s' "${min}"; return; fi
    # deprecated 列表里出现本版本 ⇒ deprecated（只比 "version":"vX.Y.Z" 这一种写法）
    local dep; dep="$(printf '%s' "${pol}" | sed -nE 's/.*"deprecated"[[:space:]]*:[[:space:]]*\[([^]]*)\].*/\1/p')"
    if printf '%s' "${dep}" | grep -Eq "\"version\"[[:space:]]*:[[:space:]]*\"v?${v#v}\""; then printf 'deprecated %s' "${min}"; return; fi
    printf 'supported %s' "${min}"
}

# =================================================================
# 暂停 / 恢复（WP-04 #296，AT-007）—— 不另造实现：调用节点自己的 `ln-node pause|resume`
# （WP-03 #283：数据目录里的 node.paused 标记；停接新活、在途任务照常收尾、心跳与注册保持）。
# 这里只做两件事：给自动化一个机读入口，以及**老版本不支持时说实话**——
# ≤ v0.1.11 的节点没有工作闸门，替它写标记文件等于假装暂停了，所以拒绝（退出码 18）。
# =================================================================

binary_supports_pause() {
    [ -x "${BIN_PATH}" ] && run_node --help 2>/dev/null | grep -Eq '^[[:space:]]+pause([[:space:]]|$)'
}
paused_json() {  # true / false / null（版本不支持暂停）
    if ! binary_supports_pause; then printf 'null'
    elif [ -e "${LN_HOME}/node.paused" ]; then printf 'true'
    else printf 'false'; fi
}
run_control() {
    local action="$1" ver="" ok=false rc=0 note=""
    if [ ! -x "${BIN_PATH}" ]; then
        rc=10; note="not installed: ${BIN_PATH} missing"
    else
        ver="$(run_node --version 2>/dev/null | head -1 || true)"
        if ! binary_supports_pause; then
            rc=18; note="installed ln-node (${ver}) has no pause/resume; upgrade by re-running the installer"
        elif run_node --config "${CONFIG_PATH}" "${action}" >&2; then
            ok=true
            if [ "${action}" = "pause" ]; then note="paused: no new work accepted; in-flight tasks finish, heartbeat and registration continue"
            else note="resumed: accepting new work"; fi
        else
            rc=15; note="ln-node ${action} failed"
        fi
    fi
    emit_json "$(printf '{"schema":"ln.node.control/v%s","action":%s,"ok":%s,"exit_code":%s,"paused":%s,"version":%s,"note":%s}' \
        "${INSTALLER_SCHEMA_VERSION}" "$(json_str "${action}")" "${ok}" "${rc}" "$(paused_json)" "$(json_str "${ver}")" "$(json_str "${note}")")"
    if [ "${JSON_MODE}" != "1" ]; then
        printf '%s: %s（paused=%s）\n' "${action}" "${note}" "$(paused_json)"
    fi
    return "${rc}"
}

run_status() {
    local installed=false running=false healthz=false registered=false did="" ver="" maddr="" mode="none"
    local problems="" sep=""
    prob() { problems="${problems}${sep}$(json_str "$1")"; sep=","; }
    if [ -x "${BIN_PATH}" ]; then
        installed=true
        ver="$(run_node --version 2>/dev/null | head -1 || true)"
    else
        prob "not installed: ${BIN_PATH} missing"
    fi
    if [ -f "${CONFIG_PATH}" ] && [ "${installed}" = "true" ]; then
        did="$(run_node --config "${CONFIG_PATH}" identity 2>/dev/null | awk '/DID:/ { print $2; exit }' || true)"
        maddr="$(awk '/^\[/{sec=$0} sec=="[metrics]" && /^[[:space:]]*bind_addr/ { gsub(/.*=[[:space:]]*"|".*/, ""); print; exit }' "${CONFIG_PATH}")"
    fi
    if [ "$(id -u)" = "0" ] && need systemctl && systemd_running && systemctl is-active --quiet libertynet-node.service 2>/dev/null; then
        running=true; mode="systemd"
    elif [ "$(uname -s)" = "Darwin" ] && need launchctl && launchctl print "gui/$(id -u)/ai.libertynet.node" >/dev/null 2>&1; then
        running=true; mode="launchd"
    elif [ -f "${PID_PATH}" ] && pid_alive "$(cat "${PID_PATH}" 2>/dev/null)"; then
        running=true; mode="background"
    fi
    [ "${running}" = "true" ] || prob "node process is not running"
    if [ -n "${maddr}" ] && curl -fsS -m 5 "http://${maddr}/healthz" >/dev/null 2>&1; then healthz=true
    else prob "local health endpoint http://${maddr:-<none>}/healthz did not answer"
    fi
    if [ -n "${did}" ] && curl -fsS -m 10 "${REGISTRY}/nodes" 2>/dev/null | grep -qF "${did}"; then registered=true
    else prob "node DID not found in ${REGISTRY}/nodes"
    fi
    local bound=false; grep -q '^operator_did' "${CONFIG_PATH}" 2>/dev/null && bound=true
    local semver sst smin
    semver="$(printf '%s' "${ver}" | sed -nE 's/^ln-node ([0-9]+\.[0-9]+\.[0-9]+).*/v\1/p')"
    set -- $(support_state "${semver}"); sst="${1:-unknown}"; smin="${2:--}"
    case "${sst}" in
        unsupported) prob "version ${semver} is below the minimum supported version ${smin}: re-run the installer to upgrade (identity is kept)" ;;
        deprecated)  prob "version ${semver} is deprecated (see ${SUPPORT_POLICY_URL})" ;;
    esac
    local consent="null"; [ -f "${CONSENT_PATH}" ] && consent="$(tr -d '\n' <"${CONSENT_PATH}")"
    local ready=false
    [ "${running}" = "true" ] && [ "${healthz}" = "true" ] && [ "${registered}" = "true" ] && ready=true
    emit_json "$(printf '{"schema":"ln.node.status/v%s","ready":%s,"installed":%s,"running":%s,"service_mode":%s,"healthz":%s,"registered":%s,"node_did":%s,"version":%s,"operator_bound":%s,"consent":%s,"registry":%s,"paused":%s,"support":{"state":%s,"min_supported":%s,"policy":%s},"problems":[%s],"diagnose_hint":"ln-node doctor --json"}' \
        "${INSTALLER_SCHEMA_VERSION}" "${ready}" "${installed}" "${running}" "$(json_str "${mode}")" "${healthz}" "${registered}" \
        "$(json_str "${did}")" "$(json_str "${ver}")" "${bound}" "${consent}" "$(json_str "${REGISTRY}")" \
        "$(paused_json)" "$(json_str "${sst}")" "$(json_str "${smin}")" "$(json_str "${SUPPORT_POLICY_URL}")" "${problems}")"
    if [ "${JSON_MODE}" != "1" ]; then
        printf 'status: %s installed=%s running=%s(%s) healthz=%s registered=%s did=%s\n' \
            "$( [ "${ready}" = "true" ] && echo READY || echo NOT_READY )" "${installed}" "${running}" "${mode}" "${healthz}" "${registered}" "${did:-?}"
        [ -n "${problems}" ] && printf '  problems: [%s]\n' "${problems}"
    fi
    [ "${installed}" = "true" ] || return 10
    [ "${ready}" = "true" ] && return 0 || return 16
}

# =================================================================
# 卸载（WP-04 #297，APP-013）
# =================================================================
# 默认：停服务 → 删 systemd unit / launchd plist / 后台 pid → 删二进制 → 在 consent.json
# 记一次「卸载即撤销授权」。**身份、配置、日志保留**（与 Windows 卸载器一致），重装即复用同一 DID。
# --purge：连 LN_HOME 一起删 = 节点身份私钥不可恢复地丢失 ⇒ 必须再给 --yes-delete-identity
# （有终端时可改为当面输入 DELETE）。
# 不做的事（如实）：注册中心注销与 Operator 绑定撤销 —— 节点侧没有 unbind/revoke 接口（not_yet_wired），
# 不在这里新造；算力 provider（earn.sh 装的 ln-coordination-node）不归本脚本管，不动它。
# 正在跑这份二进制的进程（argv[0] 精确等于 BIN_PATH，跳过僵尸）。不用 pgrep -f（会匹配到自己）。
install_pids() {
    ps -eo pid=,stat=,args= 2>/dev/null | awk -v b="${BIN_PATH}" '$2 !~ /^Z/ && $3 == b { print $1 }'
}
run_uninstall() {
    local svc="none" removed="" sep="" residual="" rsep=""
    add_removed() { removed="${removed}${sep}$(json_str "$1")"; sep=","; }
    add_resid() { residual="${residual}${rsep}$(json_str "$1")"; rsep=","; }

    if [ "${PURGE}" = "1" ] && [ "${PURGE_CONFIRMED}" != "1" ]; then
        if tty_available; then
            printf '将删除 %s（含节点身份私钥 node.key，不可恢复）。确认请输入 DELETE：' "${LN_HOME}"
            local ans=""; read -r ans </dev/tty || ans=""
            [ "${ans}" = "DELETE" ] || { STAGE_RC=2; die "未确认，不删除身份。"; }
        else
            STAGE_RC=2
            die "--purge 会删除节点身份私钥（不可恢复）：无人值守时必须同时给 --yes-delete-identity"
        fi
    fi

    # 1) systemd —— 只动 ExecStart 指向**本安装**二进制的那个 unit。
    local unit=/etc/systemd/system/libertynet-node.service
    if [ -f "${unit}" ] && grep -qF "${BIN_PATH}" "${unit}" 2>/dev/null; then
        if [ "$(id -u)" != "0" ]; then
            STAGE_RC=17; die "systemd 服务 ${unit} 属于这份安装，卸载它需要 root（sudo）"
        fi
        svc="systemd"
        if systemd_running; then
            systemctl stop libertynet-node.service >/dev/null 2>&1 || true
            systemctl disable libertynet-node.service >/dev/null 2>&1 || true
        fi
        rm -f "${unit}" && add_removed "${unit}"
        systemd_running && systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    # 2) launchd（macOS 用户域）
    local label="ai.libertynet.node" plist="${HOME}/Library/LaunchAgents/ai.libertynet.node.plist"
    if [ "$(uname -s)" = "Darwin" ] && [ -f "${plist}" ] && grep -qF "${BIN_PATH}" "${plist}" 2>/dev/null; then
        svc="launchd"
        launchctl bootout "gui/$(id -u)/${label}" >/dev/null 2>&1 || launchctl unload -w "${plist}" >/dev/null 2>&1 || true
        rm -f "${plist}" && add_removed "${plist}"
    fi
    # 3) 后台进程：pid 文件里的那个，**加上**任何 argv[0] 正是这份二进制的进程（#372-3）。
    # 只看 pid 文件不够：先跑过 `ln-node stop` 的机器，pid 文件已被删，而节点还在优雅退出
    # （NA-015：每条连接 close 最多 5 s）或根本没收到信号 —— 之前就这样删掉二进制、留下孤儿进程。
    # 先 TERM，给 15 s（与 13 号安全退出场景的上限一致），再 KILL；还活着就**不删二进制**，退 17。
    local pids="" pid keep_bin=0
    if [ -f "${PID_PATH}" ]; then pid="$(cat "${PID_PATH}" 2>/dev/null)"; pid_alive "${pid}" && pids="${pid}"; fi
    pids="${pids} $(install_pids)"
    pids="$(printf '%s\n' ${pids} | awk 'NF && !seen[$0]++' | tr '\n' ' ')"
    if [ -n "${pids// /}" ]; then
        [ "${svc}" = "none" ] && svc="background"
        # shellcheck disable=SC2086
        kill ${pids} 2>/dev/null || true
        local i=0; while [ -n "$(install_pids)" ] && [ "${i}" -lt 150 ]; do sleep 0.1; i=$((i+1)); done
        if [ -n "$(install_pids)" ]; then
            # shellcheck disable=SC2046
            kill -9 $(install_pids) 2>/dev/null || true
            sleep 0.5
        fi
    fi
    rm -f "${PID_PATH}"
    if [ -n "$(install_pids)" ]; then
        keep_bin=1   # 不删二进制、不动数据：否则就是一个没有二进制的孤儿进程（#372-3）
    fi
    local identity_kept=true
    # 4) 二进制与 PATH 链接（仍有进程在跑这份二进制时整段跳过，见上）
    if [ "${keep_bin}" = "1" ]; then
        warn "仍有进程在跑 ${BIN_PATH}（$(install_pids | tr '\n' ' ')），二进制与数据保留；结束它后再卸载。"
    else
    if [ -L /usr/local/bin/"${BIN_NAME}" ] && [ "$(readlink /usr/local/bin/"${BIN_NAME}")" = "${BIN_PATH}" ]; then
        rm -f /usr/local/bin/"${BIN_NAME}" 2>/dev/null && add_removed "/usr/local/bin/${BIN_NAME}"
    fi
    if grep -qsF "${CLI_MARK}" "${CLI_ENTRY}" && grep -qF "${BIN_PATH}" "${CLI_ENTRY}"; then
        rm -f "${CLI_ENTRY}" "${ROOT_CLI}" 2>/dev/null && add_removed "${CLI_ENTRY}"
        rmdir "${ROOT_CLI%/*}" 2>/dev/null || true
    fi
    if [ -e "${BIN_PATH}" ]; then rm -f "${BIN_PATH}" && add_removed "${BIN_PATH}"; fi
    rmdir "${BIN_DIR}" 2>/dev/null || true

    # 5) 撤销授权的记录 / 或整体删除
    if [ "${PURGE}" = "1" ]; then
        rm -rf "${LN_HOME}" && add_removed "${LN_HOME}"
        # #347：迁移留下的旧路径符号链接、空的数据根目录一并清掉（系统用户保留：无害，且可能被别处引用）
        if [ -L "$HOME/.libertynet" ] && [ "$(readlink "$HOME/.libertynet")" = "${LN_HOME}" ]; then
            rm -f "$HOME/.libertynet" && add_removed "$HOME/.libertynet"
        fi
        case "${LN_HOME}" in "${LN_DATA_ROOT}"/*) { rmdir "${LN_DATA_ROOT}" 2>/dev/null && add_removed "${LN_DATA_ROOT}"; } || true ;; esac
        identity_kept=false
    elif [ -d "${LN_HOME}" ]; then
        CONSENT_SOURCE="uninstall"; CONSENT_RELAY=no; CONSENT_INBOUND=no; CONSENT_COMPUTE=no
        write_consent_record
    fi
    fi  # keep_bin

    # 6) 复核：没有任何进程还在跑这份二进制；单元 / plist 都不在了
    # 按 argv[0] 精确比对，跳过僵尸 —— 不能用子串匹配：awk 自己的命令行里就含这个路径
    # （LIBERTYNET-EXEC-HYGIENE-001 §3 同一类错，首版实测把自己判成了残留）。
    if ps -eo stat=,args= 2>/dev/null | awk -v b="${BIN_PATH}" '$1 !~ /^Z/ && $2 == b { found=1 } END { exit !found }'; then
        add_resid "process still running: ${BIN_PATH}"
    fi
    [ -f "${unit}" ] && grep -qF "${BIN_PATH}" "${unit}" 2>/dev/null && add_resid "${unit}"
    [ -f "${plist}" ] && add_resid "${plist}"
    [ -e "${BIN_PATH}" ] && add_resid "${BIN_PATH}"

    local ok=true rc=0
    [ -n "${residual}" ] && { ok=false; rc=17; }
    emit_json "$(printf '{"schema":"ln.uninstall.result/v%s","ok":%s,"exit_code":%s,"service_mode":%s,"removed":[%s],"residual":[%s],"identity_kept":%s,"ln_home":%s,"consent_revoked":%s,"registry_deregistration":"not_yet_wired","operator_unbind":"not_yet_wired","provider":"not_touched"}' \
        "${INSTALLER_SCHEMA_VERSION}" "${ok}" "${rc}" "$(json_str "${svc}")" "${removed}" "${residual}" \
        "${identity_kept}" "$(json_str "${LN_HOME}")" "$( [ "${PURGE}" = "1" ] && echo null || echo true )")"
    if [ "${JSON_MODE}" != "1" ]; then
        if [ "${ok}" = "true" ]; then info "已卸载（${svc}）。"; else err "卸载后仍有残留：[${residual}]"; fi
        if [ "${identity_kept}" = "true" ]; then
            info "身份与配置保留在 ${LN_HOME}（重装即复用同一 DID）；授权已记为撤销：${CONSENT_PATH}"
            info "要连身份一起删：再跑一次并带 --uninstall --purge --yes-delete-identity（不可恢复）"
        fi
        warn "注册中心注销与 Operator 解绑：节点侧尚无接口（not_yet_wired），本次未做。"
    fi
    return "${rc}"
}

# =================================================================
# 主流程
# =================================================================
main() {
    parse_args "$@"
    # JSON 模式：fd 3 = 原 stdout，只放结果那一行；其余所有输出（含 ln-node 子命令）改道 stderr。
    if [ "${JSON_MODE}" = "1" ]; then
        exec 3>&1 1>&2
    fi
    case "${MODE}" in
        preflight) stage "preflight" 10; run_preflight; exit $? ;;
        status)    stage "status" 16;    run_status;    exit $? ;;
        pause|resume) stage "control" 10; run_control "${MODE}"; exit $? ;;
        uninstall) stage "uninstall" 17; run_uninstall; exit $? ;;
    esac

    T0="$(now_ms)"
    printf '%bLibertyNet Node 一键部署%b\n' "${C_B}" "${C_0}"
    testnet_notice
    stage "preflight" 10
    need curl || die "缺少 curl，请先安装后重试"
    # 记录是否全新安装（须在创建任何目录之前），并挂上失败清理钩子。
    # 钩子要挂在准入之前：被准入拒掉也得给自动化调用方一行结果，而不是只有一个退出码。
    [ -e "${LN_HOME}" ] || FRESH_INSTALL=1
    trap on_install_exit EXIT
    stage "admission" 11
    admission_gate

    stage "preflight" 10
    detect_platform
    # 授权在动任何东西之前问（Ch.18：先说清楚再开始）。
    decide_consent
    stage "config" 13
    lock_data_root
    migrate_legacy_home
    stage "artifact" 12
    T_ART0="$(now_ms)"
    install_binary
    T_ART1="$(now_ms)"
    stage "config" 13
    local config_preexisted=0
    [ -f "${CONFIG_PATH}" ] && config_preexisted=1
    write_config
    [ "${config_preexisted}" = "1" ] && apply_consent_to_existing
    write_consent_record
    # 上面几步是 root 写的；下面的 ln-node 以服务用户身份跑，要读得到。
    local owner; owner="$(home_owner)"
    if [ -n "${owner}" ]; then chown -R "${owner}:" "${LN_HOME}"; fi
    generate_identity
    stage "admission" 11
    redeem_invite
    T_CFG1="$(now_ms)"
    stage "operator" 14
    bind_operator
    T_OP1="$(now_ms)"
    stage "service" 15
    start_service
    T_SVC1="$(now_ms)"
    stage "verify" 16
    INSTALL_OK=1  # 走到这里即视为成功，关闭失败清理

    printf '\n%b%b✔ 部署完成！%b\n' "${C_G}" "${C_B}" "${C_0}"
    printf "  二进制：   %s\n" "${BIN_PATH}"
    printf "  配置：     %s\n" "${CONFIG_PATH}"
    printf "  身份：     %s\n" "${KEY_PATH}"
    printf "  注册中心： %s\n" "${REGISTRY}"
    printf "  资源授权： 中继=%s 入站=%s 算力=%s（来源：%s）\n" \
        "${CONSENT_RELAY}" "${CONSENT_INBOUND}" "${CONSENT_COMPUTE}" "${CONSENT_SOURCE}"

    # 装完就查，不让"装好了"和"连上了"混为一谈。查不通不删任何东西，也不谎报成功。
    if verify_registration; then
        REGISTERED="yes"
        T_READY="$(now_ms)"
    else
        REGISTERED="no"
        printf '\n%b节点已安装并在运行，但尚未接入网络（见上面的 ✗）。%b\n' "${C_Y}" "${C_0}"
        printf '%b你的身份与配置完好，修好网络后 `ln-node stop && ln-node start` 即可重试。%b\n' "${C_Y}" "${C_0}"
    fi

    # 装 provider。放在这里（节点已经在跑、注册已经查过）而不是更早：provider 的
    # 验收会去读注册中心，先把节点那一半落定，失败时两半分得开。
    # 它不会让安装失败 —— 装不了就在屏幕上说清为什么挣不到钱。
    # 算力 provider = 本机运行别人的计算任务 ⇒ 必须有 compute 授权（Ch.18）。
    if [ "${CONSENT_COMPUTE}" = "yes" ]; then
        install_provider
        if [ "${PROVIDER_INSTALLED:-0}" = "1" ]; then PROVIDER_STATE="installed"; else PROVIDER_STATE="not_installed"; fi
    else
        PROVIDER_STATE="skipped_no_consent"
        warn "没有算力授权：不安装算力 provider，这台机器不会运行计算任务，也挣不到 Credits。"
        warn "要参与：重跑安装并带 --consent all（或在 --consent 里加 compute）。"
    fi
    if root_cli_wanted; then
        printf "\n命令行入口：%s\n" "${CLI_ENTRY}"
        warn "root 不要执行 ${BIN_PATH}，也不要把 ${BIN_DIR} 或 ~/.libertynet/bin 放进 root 的 PATH：服务用户能改写它。"
    else
        printf "\n把 ln-node 加入 PATH（可选）：\n"
        # shellcheck disable=SC2016  # 有意保留字面 $PATH：这是打印给用户照抄的命令，不应展开
        printf '  %bexport PATH="%s:$PATH"%b\n' "${C_B}" "${BIN_DIR}" "${C_0}"
    fi

    # 引导下一步：把节点绑定到浏览器 Operator Console（双签名 Web 绑定闭环）。
    printf '\n%b下一步 — 绑定到 Operator Console：%b\n' "${C_B}" "${C_0}"
    printf '  %bln-node bind%b\n' "${C_B}" "${C_0}"
    printf "  会显示一个一次性绑定码；到 %s 输入即可完成绑定。\n" "${CONSOLE:-https://libertynet.ai/console}"

    printf "\n常用命令：\n"
    printf "  ln-node bind       绑定到 Operator Console（拿绑定码去网页授权）\n"
    printf "  ln-node chat       和我对话（关键词问答）\n"
    printf "  ln-node status     看节点状态\n"
    printf "  ln-node earnings   看 Operator 收益（测试估算，不是账本余额）\n"
    printf "  ln-node operator   查看/创建/绑定 Operator 钱包\n"
    printf "  ln-node stop       停止后台节点\n"
    printf "  ln-node --version  查看版本（版本号 + git SHA + 构建时间）\n"

    # 挣钱这件事只说实话。`ln-node earnings` 会打印一个「预计产出 15–20
    # 测试 Credits/日」的模拟估算 —— 那是模拟，不是这台机器的实际能力。
    if [ "${PROVIDER_INSTALLED:-0}" = "1" ]; then
        printf '\n%b收入：%b这台机器装了算力 provider，已注册到注册中心。\n' "${C_G}" "${C_0}"
        # 同上：将来时 + 说清要等多久，和 earn.sh 的收尾段一个强度。
        printf '      协调器每 120 秒重读一次注册中心，所以最多 4 分钟后你会进候选池；\n'
        printf '      进了之后有任务就派给你（有没有任务取决于当下有没有人下单，\n'
        printf '      不取决于这台机器 —— 等半天没动静不代表装坏了）。\n'
        printf '      账本收款方是 provider 的 DID；`ln-node earnings` 打印的是模拟估算，\n'
        printf '      不是账本余额。\n'
    fi
    testnet_notice

    local final_rc=0
    if [ "${REQUIRE_READY}" = "1" ] && [ "${REGISTERED}" != "yes" ]; then
        final_rc=16
        LAST_ERR="registration not confirmed (--require-ready)"
    fi
    emit_install_result "${final_rc}"
    exit "${final_rc}"
}

# LN_LIB_ONLY=1 时只定义函数、不执行安装 —— 供 tests/ 里的测试 source 本文件后
# 单独调用 download_prebuilt 等函数。正常 `curl | bash` 路径不设这个变量，行为不变。
if [ -z "${LN_LIB_ONLY:-}" ]; then
    main "$@"
fi
