/*
 * JioJoin Desktop engine: a headless PJSUA process driven by the Electron
 * main process over newline-delimited JSON.
 *
 *   stdin   one JSON command per line   {"id":1,"cmd":"hello"}
 *   stdout  one JSON message per line   {"id":1,"ok":true,...} or {"event":...}
 *   stderr  human-readable log lines    "<level> <text>"
 *
 * Secrets arrive only on stdin (never argv or the environment), and SIP
 * message logging stays off so logs never carry credentials.
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 */
#include <pjsua-lib/pjsua.h>
#include <pjlib-util/json.h>

#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#  include <io.h>
#  define dup _dup
#  define dup2 _dup2
#  define fdopen _fdopen
#else
#  include <unistd.h>
#endif
#ifdef __APPLE__
#  include <stdatomic.h>
#  include <CoreAudio/CoreAudio.h>
#  include <CoreFoundation/CoreFoundation.h>
#endif

#include "jsonout.h"

#define ENGINE_VERSION "1.0.0"
#define PROTOCOL_VERSION 1
#define USER_AGENT "JioJoinDesktop/" ENGINE_VERSION " JUICEJSE/1.4.3"
#define CLOCK_RATE 16000
#define EC_TAIL_MS 200
#define SAMPLES_PER_FRAME (CLOCK_RATE / 50)
#define MAX_LINE 16384

/* IMS feature tags JUICE expects on an MMTel voice client.
 * The MMTel service tag rides on every dialog Contact; the RCS application
 * and telephony tags ride on REGISTER only. */
#define DIALOG_FEATURE_TAGS                                                \
    ";+g.3gpp.icsi-ref=\"urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel\""
#define REG_FEATURE_TAGS                                                   \
    ";+g.3gpp.iari-ref=\"urn%3Aurn-7%3A3gpp-application.ims.iari.rcs.jio.eucr\"" \
    ";+g.gsma.rcs.telephony=\"none\""

static struct engine {
    pj_pool_t *pool;
    pj_mutex_t *out_mutex;
    pj_mutex_t *state_mutex;
    FILE *out;

    pjsua_transport_id tls;
    pjsua_acc_id acc;
    char pani[160];
    char preferred_identity[320];
    char tls_name[160];

    pjsua_call_id call;
    pj_bool_t dialing;
    char remote_number[96];
    char remote_name[128];
    /* The gateway cancelled a ringing call because another device answered. */
    pj_bool_t answered_elsewhere;

    /* Secondary call slot for call waiting / hold-and-swap (JUICE allows 2). */
    pjsua_call_id second_call;
    pj_bool_t second_waiting;
    char second_number[96];
    char second_name[128];
    pj_bool_t second_elsewhere;

    pjmedia_port *ring_port, *ringback_port, *waiting_port, *test_port, *null_port;
    pjsua_conf_port_id ring_slot, ringback_slot, waiting_slot, test_slot, null_slot;
    pj_bool_t ring_on, ringback_on, waiting_on, meter_on, muted;
    uintptr_t meter_gen, test_tone_gen;
    pj_bool_t meter_sampled;
    unsigned meter_rx, meter_tx;
    pj_bool_t fallback;
    unsigned recoveries;
    pj_bool_t ca_listening;

    char input_name[PJMEDIA_AUD_DEV_INFO_NAME_LEN + 16];
    char output_name[PJMEDIA_AUD_DEV_INFO_NAME_LEN + 16];
} g;

static void state_lock(void)
{
    if (g.state_mutex) pj_mutex_lock(g.state_mutex);
}

static void state_unlock(void)
{
    if (g.state_mutex) pj_mutex_unlock(g.state_mutex);
}

/* ------------------------------------------------------------------ */
/* Output                                                             */
/* ------------------------------------------------------------------ */

static pjsua_call_id primary_call(void)
{
    pjsua_call_id id;
    state_lock();
    id = g.call;
    state_unlock();
    return id;
}

static void emit_line(const char *line, size_t length)
{
    if (g.out_mutex) pj_mutex_lock(g.out_mutex);
    fwrite(line, 1, length, g.out);
    fflush(g.out);
    if (g.out_mutex) pj_mutex_unlock(g.out_mutex);
}

static void emit(jb *b)
{
    jb_end(b);
    emit_line(b->buf, b->len);
}

static void log_cb(int level, const char *data, int len)
{
    while (len > 0 && (data[len - 1] == '\n' || data[len - 1] == '\r')) len--;
    /* Never emit PJSIP's level-4 DTMF digit traces (e.g. IVR PINs). */
    if (level >= 4 && len > 0) {
        char copy[256];
        int n = len < (int)sizeof(copy) - 1 ? len : (int)sizeof(copy) - 1;
        memcpy(copy, data, (size_t)n);
        copy[n] = '\0';
        if (strstr(copy, "dialing DTMF") || strstr(copy, "Sending DTMF digit"))
            return;
    }
    fprintf(stderr, "%d %.*s\n", level, len, data);
    fflush(stderr);
}

static void logf_(int level, const char *fmt, ...)
{
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    log_cb(level, buf, (int)strlen(buf));
}

static const char *errstr(pj_status_t status, char *buf, size_t size)
{
    pj_strerror(status, buf, size);
    return buf;
}

static void reply_begin(jb *b, int id, pj_bool_t ok)
{
    jb_init(b);
    jb_int(b, "id", id);
    jb_bool(b, "ok", ok);
}

static void reply_simple(int id)
{
    jb b;
    reply_begin(&b, id, PJ_TRUE);
    emit(&b);
}

static void reply_error(int id, const char *message)
{
    jb b;
    reply_begin(&b, id, PJ_FALSE);
    jb_str(&b, "error", message, -1);
    emit(&b);
}

static void reply_status(int id, const char *what, pj_status_t status)
{
    char err[160], msg[256];
    snprintf(msg, sizeof(msg), "%s: %s", what, errstr(status, err, sizeof(err)));
    reply_error(id, msg);
}

/* ------------------------------------------------------------------ */
/* JSON input helpers                                                 */
/* ------------------------------------------------------------------ */

static pj_json_elem *jfind(pj_json_elem *obj, const char *name)
{
    pj_json_elem *child;
    if (!obj || obj->type != PJ_JSON_VAL_OBJ) return NULL;
    child = obj->value.children.next;
    while (child != (pj_json_elem *)&obj->value.children) {
        if (pj_strcmp2(&child->name, name) == 0) return child;
        child = child->next;
    }
    return NULL;
}

static pj_str_t jstr(pj_json_elem *obj, const char *name)
{
    pj_json_elem *el = jfind(obj, name);
    pj_str_t empty = {NULL, 0};
    if (el && el->type == PJ_JSON_VAL_STRING) return el->value.str;
    return empty;
}

static int jint(pj_json_elem *obj, const char *name, int fallback)
{
    pj_json_elem *el = jfind(obj, name);
    if (el && el->type == PJ_JSON_VAL_NUMBER) return (int)el->value.num;
    return fallback;
}

static pj_bool_t jbool(pj_json_elem *obj, const char *name, pj_bool_t fallback)
{
    pj_json_elem *el = jfind(obj, name);
    if (el && el->type == PJ_JSON_VAL_BOOL) return el->value.is_true;
    return fallback;
}

static void copy_str(char *dst, size_t size, const pj_str_t *src)
{
    size_t n = (size_t)src->slen < size - 1 ? (size_t)src->slen : size - 1;
    if (src->slen > 0) memcpy(dst, src->ptr, n);
    else n = 0;
    dst[n] = '\0';
}

/* ------------------------------------------------------------------ */
/* P-Access-Network-Info on every request and response                */
/* ------------------------------------------------------------------ */

static pj_status_t pani_on_tx_msg(pjsip_tx_data *tdata)
{
    static const pj_str_t PANI = {"P-Access-Network-Info", 21};
    static const pj_str_t UA = {"User-Agent", 10};
    static const pj_str_t PEM = {"P-Early-Media", 13};
    static const pj_str_t PEM_VAL = {"supported", 9};
    static const pj_str_t XCLIENT = {"X-Client", 8};
    static const pj_str_t XCLIENT_VAL = {"JSE", 3};

    /* 100 Trying is hop-by-hop and does not carry IMS access headers. */
    if (tdata->msg->type == PJSIP_RESPONSE_MSG &&
        tdata->msg->line.status.code == 100)
        return PJ_SUCCESS;

    /* Retransmissions and auth retries reuse the tdata, so add once. */
    if (g.pani[0] && !pjsip_msg_find_hdr_by_name(tdata->msg, &PANI, NULL)) {
        pj_str_t value = pj_str(g.pani);
        pjsip_msg_add_hdr(tdata->msg,
                          (pjsip_hdr *)pjsip_generic_string_hdr_create(
                              tdata->pool, &PANI, &value));
    }
    /* Match JUICE (VvmSession::AddPEarlyMediaHdr / onReadyToSend): advertise
     * early-media support on INVITEs and identify as a JSE client on dialogs. */
    if (tdata->msg->type == PJSIP_REQUEST_MSG &&
        tdata->msg->line.req.method.id == PJSIP_INVITE_METHOD)
    {
        if (!pjsip_msg_find_hdr_by_name(tdata->msg, &PEM, NULL)) {
            pjsip_msg_add_hdr(tdata->msg,
                              (pjsip_hdr *)pjsip_generic_string_hdr_create(
                                  tdata->pool, &PEM, &PEM_VAL));
        }
        if (!pjsip_msg_find_hdr_by_name(tdata->msg, &XCLIENT, NULL)) {
            pjsip_msg_add_hdr(tdata->msg,
                              (pjsip_hdr *)pjsip_generic_string_hdr_create(
                                  tdata->pool, &XCLIENT, &XCLIENT_VAL));
        }
    }
    /* PJSIP adds User-Agent to requests only; IMS responses (180, 200 OK)
     * benefit from carrying it and X-Client as well. */
    if (tdata->msg->type == PJSIP_RESPONSE_MSG) {
        if (!pjsip_msg_find_hdr_by_name(tdata->msg, &UA, NULL)) {
            pj_str_t value = pj_str(USER_AGENT);
            pjsip_msg_add_hdr(tdata->msg,
                              (pjsip_hdr *)pjsip_generic_string_hdr_create(
                                  tdata->pool, &UA, &value));
        }
        if (!pjsip_msg_find_hdr_by_name(tdata->msg, &XCLIENT, NULL)) {
            pjsip_msg_add_hdr(tdata->msg,
                              (pjsip_hdr *)pjsip_generic_string_hdr_create(
                                  tdata->pool, &XCLIENT, &XCLIENT_VAL));
        }
    }
    return PJ_SUCCESS;
}

/* Runs before the transport layer prints the message into its buffer. */
static pjsip_module mod_pani = {
    NULL, NULL,
    {"mod-jio-pani", 12},
    -1,
    PJSIP_MOD_PRIORITY_TRANSPORT_LAYER + 1,
    NULL, NULL, NULL, NULL,
    NULL, NULL,
    &pani_on_tx_msg,
    &pani_on_tx_msg,
    NULL,
};

/* ------------------------------------------------------------------ */
/* Tones                                                              */
/* ------------------------------------------------------------------ */

static void tone_create(const char *name, pjmedia_port **port,
                        pjsua_conf_port_id *slot)
{
    pj_str_t label = pj_str((char *)name);
    *slot = PJSUA_INVALID_ID;
    if (pjmedia_tonegen_create2(g.pool, &label, CLOCK_RATE, 1,
                                SAMPLES_PER_FRAME, 16, 0, port) != PJ_SUCCESS)
    {
        *port = NULL;
        return;
    }
    pjsua_conf_add_port(g.pool, *port, slot);
}

static void recover_audio_device(void *);
static pj_bool_t audio_needed(void);
static void retry_bridge(void)
{
    if (g.recoveries < 3 && audio_needed()) {
        unsigned delay = 300u << g.recoveries++;
        pjsua_schedule_timer2(&recover_audio_device, NULL, delay);
    }
}

static pj_status_t ensure_audio(void);
static void emit_audio_error(const char *, pj_status_t);

static void tone_start(pjmedia_port *port, pjsua_conf_port_id slot,
                       const pjmedia_tone_desc *tones, unsigned count,
                       pj_bool_t loop)
{
    if (!port || slot == PJSUA_INVALID_ID) return;
    pjmedia_tonegen_stop(port);
    pjmedia_tonegen_play(port, count, tones, loop ? PJMEDIA_TONEGEN_LOOP : 0);
    pj_status_t status = ensure_audio();
    if (status == PJ_SUCCESS) status = pjsua_conf_connect(slot, 0);
    if (status != PJ_SUCCESS) { emit_audio_error("tone", status); retry_bridge(); }
}

static void tone_stop(pjmedia_port *port, pjsua_conf_port_id slot)
{
    if (!port || slot == PJSUA_INVALID_ID) return;
    pjsua_conf_disconnect(slot, 0);
    pjmedia_tonegen_stop(port);
}

static void ring_start(void)
{
    /* A soft three-note chime, repeated every 2.6 s. */
    static const pjmedia_tone_desc tones[] = {
        {659, 0, 170, 40, 9000, 0},
        {831, 0, 170, 40, 9000, 0},
        {988, 0, 380, 1800, 9000, 0},
    };
    if (g.ring_on) return;
    g.ring_on = PJ_TRUE;
    tone_start(g.ring_port, g.ring_slot, tones, PJ_ARRAY_SIZE(tones), PJ_TRUE);
}

static void ring_stop(void)
{
    if (!g.ring_on) return;
    g.ring_on = PJ_FALSE;
    tone_stop(g.ring_port, g.ring_slot);
}

static void ringback_start(void)
{
    /* Indian ringing tone: 400 Hz modulated at 25 Hz, 0.4 on / 0.2 off /
     * 0.4 on / 2.0 off. 375 Hz + 425 Hz is that modulation exactly. */
    static const pjmedia_tone_desc tones[] = {
        {375, 425, 400, 200, 6000, 0},
        {375, 425, 400, 2000, 6000, 0},
    };
    if (g.ringback_on) return;
    g.ringback_on = PJ_TRUE;
    tone_start(g.ringback_port, g.ringback_slot, tones, PJ_ARRAY_SIZE(tones),
               PJ_TRUE);
}

static void ringback_stop(void)
{
    if (!g.ringback_on) return;
    g.ringback_on = PJ_FALSE;
    tone_stop(g.ringback_port, g.ringback_slot);
}

static void waiting_beep_start(void)
{
    /* Subtle 440 Hz call-waiting double beep every 4 s. */
    static const pjmedia_tone_desc tones[] = {
        {440, 0, 120, 120, 5000, 0},
        {440, 0, 120, 3640, 5000, 0},
    };
    if (g.waiting_on) return;
    g.waiting_on = PJ_TRUE;
    tone_start(g.waiting_port, g.waiting_slot, tones, PJ_ARRAY_SIZE(tones), PJ_TRUE);
}

static void waiting_beep_stop(void)
{
    if (!g.waiting_on) return;
    g.waiting_on = PJ_FALSE;
    tone_stop(g.waiting_port, g.waiting_slot);
}

static void test_tone_done(void *user_data)
{
    uintptr_t gen = (uintptr_t)user_data;
    state_lock();
    if (gen != g.test_tone_gen) {
        state_unlock();
        return;
    }
    state_unlock();
    tone_stop(g.test_port, g.test_slot);
}

/* ------------------------------------------------------------------ */
/* Audio devices                                                      */
/* ------------------------------------------------------------------ */

static void emit_audio_error(const char *what, pj_status_t status)
{
    char err[160], msg[256];
    jb b;
    snprintf(msg, sizeof(msg), "%s: %s", what, errstr(status, err, sizeof(err)));
    logf_(2, "audio error: %s", msg);
    jb_init(&b);
    jb_str(&b, "event", "audioError", -1);
    jb_str(&b, "error", msg, -1);
    emit(&b);
}

#ifdef __APPLE__
/* PJMEDIA's negative default indices prefer the first duplex device, even
 * when that is a virtual loopback. Resolve each HAL default explicitly. */
extern AudioDeviceID jio_ca_device_id(unsigned index);

static AudioDeviceID ca_default(pj_bool_t input)
{
    AudioObjectPropertyAddress addr = {
        input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioDeviceID id = kAudioObjectUnknown;
    UInt32 len = sizeof(id);
    return AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &len, &id)
        ? kAudioObjectUnknown : id;
}
#endif

/* Keep legacy pins readable. Only duplicate display names need a stable
 * discriminator. Never persist or expose a raw hardware UID. */
static void device_label(char *label, size_t size, const pjmedia_aud_dev_info *info,
                         unsigned count, unsigned index)
{
    snprintf(label, size, "%s", info[index].name);
#ifdef __APPLE__
    size_t n = strlen(info[index].name);
    /* Keep a tagged pin selectable after its duplicate is unplugged. */
    pj_bool_t tagged = (!strncmp(g.input_name, info[index].name, n) &&
                        !strncmp(g.input_name + n, " [", 2)) ||
                       (!strncmp(g.output_name, info[index].name, n) &&
                        !strncmp(g.output_name + n, " [", 2));
    for (unsigned j = 0; j < count; ++j) {
        if (!tagged && (j == index || strcmp(info[j].name, info[index].name))) continue;
        AudioObjectPropertyAddress addr = { kAudioDevicePropertyDeviceUID,
            kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        CFStringRef uid = NULL;
        UInt32 len = sizeof(uid);
        char bytes[1024];
        if (!AudioObjectGetPropertyData(jio_ca_device_id(index), &addr, 0, NULL, &len, &uid) && uid) {
            if (CFStringGetCString(uid, bytes, sizeof(bytes), kCFStringEncodingUTF8)) {
                uint32_t tag = 2166136261u;
                for (const unsigned char *p = (unsigned char *)bytes; *p; ++p)
                    tag = (tag ^ *p) * 16777619u;
                snprintf(label, size, "%s [%08x]", info[index].name, tag);
            }
            CFRelease(uid);
        }
        break;
    }
#endif
}

static int resolve_device(const pjmedia_aud_dev_info *info, unsigned count,
                          const char *name, pj_bool_t input, pj_bool_t *fallback)
{
    unsigned i;
    if (*name) {
        for (i = 0; i < count; ++i) {
            char label[sizeof(g.input_name)];
            if (!(input ? info[i].input_count : info[i].output_count)) continue;
            device_label(label, sizeof(label), info, count, i);
            if (!strcmp(label, name)) return (int)i;
        }
        *fallback = PJ_TRUE;
    }
#ifdef __APPLE__
    AudioDeviceID current = ca_default(input);
    if (current != kAudioObjectUnknown) {
        for (i = 0; i < count; ++i)
            if ((input ? info[i].input_count : info[i].output_count) &&
                jio_ca_device_id(i) == current) return (int)i;
    }
    return PJMEDIA_AUD_INVALID_DEV;
#else
    return input ? PJMEDIA_AUD_DEFAULT_CAPTURE_DEV : PJMEDIA_AUD_DEFAULT_PLAYBACK_DEV;
#endif
}

static pj_status_t configure_audio(pj_bool_t open_now, pj_bool_t defaults)
{
    pjmedia_aud_dev_info info[64];
    unsigned count = PJ_ARRAY_SIZE(info);
    pjsua_snd_dev_param prm;
    pj_status_t status;
    pj_bool_t fallback = defaults;
    const char *in = defaults ? "" : g.input_name;
    const char *out = defaults ? "" : g.output_name;

    if (pjsua_snd_is_active()) {
        status = pjsua_set_null_snd_dev();
        if (status != PJ_SUCCESS) return status;
    }
    /* A device may keep its name and index but acquire a new AudioDeviceID. */
    status = pjmedia_aud_dev_refresh();
    if (status != PJ_SUCCESS) return status;
    status = pjsua_enum_aud_devs(info, &count);
    if (status != PJ_SUCCESS) return status;
    pjsua_snd_dev_param_default(&prm);
    prm.capture_dev = resolve_device(info, count, in, PJ_TRUE, &fallback);
    prm.playback_dev = resolve_device(info, count, out, PJ_FALSE, &fallback);
    if (prm.capture_dev == PJMEDIA_AUD_INVALID_DEV ||
        prm.playback_dev == PJMEDIA_AUD_INVALID_DEV) return PJMEDIA_EAUD_INVDEV;
    /* VoiceProcessingIO overrides arbitrary device selections. */
    status = pjsua_set_ec(EC_TAIL_MS, (*in || *out) ? PJMEDIA_ECHO_USE_SW_ECHO : 0);
    if (status != PJ_SUCCESS) return status;
    prm.mode = open_now ? 0 : PJSUA_SND_DEV_NO_IMMEDIATE_OPEN;
    status = pjsua_set_snd_dev2(&prm);
    if (status == PJ_SUCCESS) {
        g.fallback = fallback;
        logf_(3, "audio devices=%u capture=%d playback=%d open=%d fallback=%d",
              count, prm.capture_dev, prm.playback_dev, open_now, fallback);
    }
    return status;
}

static pj_status_t apply_devices(pj_bool_t open_now)
{
    if (getenv("JIOJOIN_ENGINE_NULL_AUDIO")) return PJ_SUCCESS;
    pj_status_t status = configure_audio(open_now, PJ_FALSE);
    if (status != PJ_SUCCESS) status = configure_audio(open_now, PJ_FALSE);
    if (status != PJ_SUCCESS && (g.input_name[0] || g.output_name[0]))
        status = configure_audio(open_now, PJ_TRUE);
    return status;
}

static pj_status_t ensure_audio(void)
{
    return pjsua_snd_is_active() ? PJ_SUCCESS : apply_devices(PJ_TRUE);
}

static void on_call_media_state(pjsua_call_id call_id);

static pj_bool_t audio_needed(void)
{
    state_lock();
    pj_bool_t needed = g.call != PJSUA_INVALID_ID || g.meter_on || g.ring_on ||
                       g.ringback_on || g.waiting_on;
    state_unlock();
    return needed;
}

/* Reopening a device does not recreate conference edges whose first
 * connect failed. Reconcile from the current dialog, never a cached slot. */
static pj_status_t restore_audio(void)
{
    pj_bool_t live = audio_needed() || pjsua_snd_is_active();
    pj_status_t status = apply_devices(live);
    if (status != PJ_SUCCESS || !live) return status;
    if (g.ring_on && g.ring_slot >= 0) status = pjsua_conf_connect(g.ring_slot, 0);
    if (g.ringback_on && g.ringback_slot >= 0) status = pjsua_conf_connect(g.ringback_slot, 0);
    if (g.waiting_on && g.waiting_slot >= 0) {
        pj_status_t st = pjsua_conf_connect(g.waiting_slot, 0);
        if (st != PJ_SUCCESS) status = st;
    }
    if (g.meter_on) {
        pj_status_t st = pjsua_conf_connect(0, g.null_slot);
        if (st != PJ_SUCCESS) status = st;
    }
    pjsua_call_id call = primary_call();
    if (call != PJSUA_INVALID_ID) on_call_media_state(call);
    return status;
}

static void recover_audio_device(void *user_data)
{
    PJ_UNUSED_ARG(user_data);
    if (!audio_needed()) return;
    pj_status_t status = restore_audio();
    if (status != PJ_SUCCESS) { emit_audio_error("audio recovery failed", status); retry_bridge(); }
}

static pj_status_t on_aud_dev_event(pjmedia_event *event, void *user_data)
{
    PJ_UNUSED_ARG(user_data);
    if (event->type == PJMEDIA_EVENT_AUD_DEV_ERROR) {
        emit_audio_error("audio device disconnected", event->data.aud_dev_err.status);
        pjsua_schedule_timer2(&recover_audio_device, NULL, 100);
    }
    return PJ_SUCCESS;
}

#ifdef __APPLE__
static const char *ca_transport_label(UInt32 transport)
{
    switch (transport) {
    case kAudioDeviceTransportTypeBuiltIn: return "builtin";
    case kAudioDeviceTransportTypeBluetooth:
    case kAudioDeviceTransportTypeBluetoothLE: return "bluetooth";
    case kAudioDeviceTransportTypeUSB: return "usb";
    case kAudioDeviceTransportTypeVirtual: return "virtual";
    case kAudioDeviceTransportTypeAggregate: return "aggregate";
    case kAudioDeviceTransportTypeHDMI:
    case kAudioDeviceTransportTypeDisplayPort: return "hdmi";
    default: return "other";
    }
}

static void ca_device_meta(unsigned index, const char **transport_out, int *rate_out)
{
    AudioDeviceID id = jio_ca_device_id(index);
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 transport, len = sizeof(transport);
    Float64 rate;
    if (id == kAudioObjectUnknown) return;
    if (!AudioObjectGetPropertyData(id, &addr, 0, NULL, &len, &transport))
        *transport_out = ca_transport_label(transport);
    addr.mSelector = kAudioDevicePropertyNominalSampleRate;
    len = sizeof(rate);
    if (!AudioObjectGetPropertyData(id, &addr, 0, NULL, &len, &rate))
        *rate_out = (int)rate;
}

/* CoreAudio calls us on a foreign thread. Do no PJ work there. */
enum { INPUT_CHANGED = 1, OUTPUT_CHANGED = 2, LIST_CHANGED = 4 };
static atomic_uint ca_changes;

static OSStatus ca_property_listener(AudioObjectID object, UInt32 count,
                                     const AudioObjectPropertyAddress addresses[],
                                     void *data)
{
    unsigned flags = 0;
    for (UInt32 i = 0; i < count; ++i) {
        switch (addresses[i].mSelector) {
        case kAudioHardwarePropertyDefaultInputDevice: flags |= INPUT_CHANGED; break;
        case kAudioHardwarePropertyDefaultOutputDevice: flags |= OUTPUT_CHANGED; break;
        case kAudioHardwarePropertyDevices: flags |= LIST_CHANGED; break;
        }
    }
    atomic_fetch_or(&ca_changes, flags);
    return noErr;
}

/* A monitor waking up can change the inventory without changing either
 * live endpoint. PJMEDIA permits refreshing with open streams. Retain the
 * stream only if both indices AND their underlying HAL IDs still match. */
static pj_bool_t ca_route_unchanged(void)
{
    int cap, play;
    pjmedia_aud_dev_info info[64];
    unsigned count = PJ_ARRAY_SIZE(info);
    pj_bool_t fallback = PJ_FALSE;
    if (g.fallback || g.recoveries || !pjsua_snd_is_active() ||
        pjsua_get_snd_dev(&cap, &play) != PJ_SUCCESS || cap < 0 || play < 0)
        return PJ_FALSE;
    AudioDeviceID mic = jio_ca_device_id(cap), speaker = jio_ca_device_id(play);
    if (!mic || !speaker || pjmedia_aud_dev_refresh() != PJ_SUCCESS ||
        pjsua_enum_aud_devs(info, &count) != PJ_SUCCESS)
        return PJ_FALSE;
    return resolve_device(info, count, g.input_name, PJ_TRUE, &fallback) == cap &&
           resolve_device(info, count, g.output_name, PJ_FALSE, &fallback) == play &&
           !fallback && jio_ca_device_id(cap) == mic && jio_ca_device_id(play) == speaker;
}

static void ca_poll(void *data)
{
    unsigned flags = atomic_exchange(&ca_changes, 0);
    if (flags) {
        jb b;
        if ((flags & LIST_CHANGED) || g.fallback || (audio_needed() && !pjsua_snd_is_active()) ||
            ((flags & INPUT_CHANGED) && !g.input_name[0]) ||
            ((flags & OUTPUT_CHANGED) && !g.output_name[0])) {
            if (!ca_route_unchanged()) {
                pj_status_t status = restore_audio();
                if (status != PJ_SUCCESS) { emit_audio_error("route change", status); retry_bridge(); }
            }
        }
        jb_init(&b);
        jb_str(&b, "event", "devicesChanged", -1);
        emit(&b);
    }
    pjsua_schedule_timer2(&ca_poll, NULL, 250);
}

static void ca_listen_start(void)
{
    static const AudioObjectPropertySelector selectors[] = {
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDefaultInputDevice,
    };
    unsigned i;
    if (g.ca_listening || getenv("JIOJOIN_ENGINE_NULL_AUDIO")) return;
    for (i = 0; i < PJ_ARRAY_SIZE(selectors); i++) {
        AudioObjectPropertyAddress addr = {
            selectors[i],
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListener(kAudioObjectSystemObject, &addr,
                                       &ca_property_listener, NULL);
    }
    g.ca_listening = PJ_TRUE;
    pjsua_schedule_timer2(&ca_poll, NULL, 250);
}

static void ca_listen_stop(void)
{
    static const AudioObjectPropertySelector selectors[] = {
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDefaultInputDevice,
    };
    unsigned i;
    if (!g.ca_listening) return;
    for (i = 0; i < PJ_ARRAY_SIZE(selectors); i++) {
        AudioObjectPropertyAddress addr = {
            selectors[i],
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &addr,
                                          &ca_property_listener, NULL);
    }
    g.ca_listening = PJ_FALSE;
}
#endif

static void meter_tick(void *user_data)
{
    uintptr_t gen = (uintptr_t)user_data;
    unsigned tx = 0, rx = 0;
    pj_bool_t changed;
    state_lock();
    if (!g.meter_on || gen != g.meter_gen) {
        state_unlock();
        return;
    }
    state_unlock();
    pjsua_conf_get_signal_level(0, &tx, &rx);
    state_lock();
    if (!g.meter_on || gen != g.meter_gen) {
        state_unlock();
        return;
    }
    changed = !g.meter_sampled || g.meter_rx != rx || g.meter_tx != tx;
    g.meter_rx = rx;
    g.meter_tx = tx;
    g.meter_sampled = PJ_TRUE;
    state_unlock();
    if (changed) {
        char line[96];
        int n = snprintf(line, sizeof(line),
                         "{\"event\":\"level\",\"mic\":%u,\"speaker\":%u}\n", rx, tx);
        if (n > 0 && (size_t)n < sizeof(line)) emit_line(line, (size_t)n);
    }
    pjsua_schedule_timer2(&meter_tick, (void *)gen, 80);
}

/* ------------------------------------------------------------------ */
/* Calls                                                              */
/* ------------------------------------------------------------------ */

/* Splits a From / P-Asserted-Identity value into number and display name. */
static void parse_party(const pj_str_t *value, char *number, size_t number_size,
                        char *name, size_t name_size)
{
    pj_pool_t *pool;
    pj_str_t copy;
    pjsip_uri *uri;

    number[0] = name[0] = '\0';
    if (value->slen <= 0) return;

    pool = pjsua_pool_create("party", 1024, 1024);
    pj_strdup_with_null(pool, &copy, value);
    uri = pjsip_parse_uri(pool, copy.ptr, copy.slen, PJSIP_PARSE_URI_AS_NAMEADDR);
    if (uri) {
        pjsip_name_addr *na = (pjsip_name_addr *)uri;
        pjsip_uri *inner = (pjsip_uri *)pjsip_uri_get_uri(uri);
        if (PJSIP_URI_SCHEME_IS_SIP(uri) || PJSIP_URI_SCHEME_IS_SIPS(uri)) {
            copy_str(number, number_size, &((pjsip_sip_uri *)inner)->user);
        } else if (PJSIP_URI_SCHEME_IS_TEL(uri)) {
            copy_str(number, number_size, &((pjsip_tel_uri *)inner)->number);
        }
        copy_str(name, name_size, &na->display);
    }
    pj_pool_release(pool);
}

static const char *call_state_name(const pjsua_call_info *ci)
{
    switch (ci->state) {
    case PJSIP_INV_STATE_CALLING: return "calling";
    case PJSIP_INV_STATE_INCOMING: return "incoming";
    case PJSIP_INV_STATE_EARLY:
        return ci->role == PJSIP_ROLE_UAC ? "ringing" : "incoming";
    case PJSIP_INV_STATE_CONNECTING: return "connecting";
    case PJSIP_INV_STATE_CONFIRMED: return "active";
    case PJSIP_INV_STATE_DISCONNECTED: return "ended";
    default: return "calling";
    }
}

static pjsua_call_media_status audio_status(const pjsua_call_info *ci,
                                            pjsua_conf_port_id *slot,
                                            unsigned *med_idx)
{
    unsigned i;
    for (i = 0; i < ci->media_cnt; i++) {
        if (ci->media[i].type == PJMEDIA_TYPE_AUDIO) {
            if (slot) *slot = ci->media[i].stream.aud.conf_slot;
            if (med_idx) *med_idx = i;
            return ci->media[i].status;
        }
    }
    if (slot) *slot = PJSUA_INVALID_ID;
    if (med_idx) *med_idx = 0;
    return PJSUA_CALL_MEDIA_NONE;
}

static void emit_call(pjsua_call_id call_id, const pjsua_call_info *ci)
{
    jb b;
    unsigned med_idx = 0;
    pjsua_call_media_status media = audio_status(ci, NULL, &med_idx);
    char number[sizeof(g.remote_number)], name[sizeof(g.remote_name)];
    pj_bool_t muted, elsewhere, is_second, waiting;

    state_lock();
    is_second = (call_id == g.second_call);
    if (is_second) {
        snprintf(number, sizeof(number), "%s", g.second_number);
        snprintf(name, sizeof(name), "%s", g.second_name);
        elsewhere = g.second_elsewhere;
        waiting = g.second_waiting;
    } else {
        snprintf(number, sizeof(number), "%s", g.remote_number);
        snprintf(name, sizeof(name), "%s", g.remote_name);
        elsewhere = g.answered_elsewhere;
        waiting = PJ_FALSE;
    }
    muted = g.muted;
    state_unlock();

    jb_init(&b);
    jb_str(&b, "event", "call", -1);
    jb_int(&b, "callId", call_id);
    jb_str(&b, "direction", ci->role == PJSIP_ROLE_UAC ? "out" : "in", -1);
    jb_str(&b, "state", call_state_name(ci), -1);
    jb_str(&b, "number", number, -1);
    jb_str(&b, "name", name, -1);
    jb_int(&b, "code", ci->last_status);
    jb_str(&b, "reason", ci->last_status_text.ptr, (int)ci->last_status_text.slen);
    jb_bool(&b, "held", media == PJSUA_CALL_MEDIA_LOCAL_HOLD);
    jb_bool(&b, "remoteHeld", media == PJSUA_CALL_MEDIA_REMOTE_HOLD);
    jb_bool(&b, "muted", muted);
    if (is_second) jb_bool(&b, "secondary", PJ_TRUE);
    if (waiting) jb_bool(&b, "waiting", PJ_TRUE);
    if (ci->state == PJSIP_INV_STATE_DISCONNECTED && elsewhere)
        jb_bool(&b, "elsewhere", PJ_TRUE);
    if (media == PJSUA_CALL_MEDIA_ACTIVE) {
        pjsua_stream_info si;
        if (pjsua_call_get_stream_info(call_id, med_idx, &si) == PJ_SUCCESS &&
            si.type == PJMEDIA_TYPE_AUDIO)
        {
            jb_str(&b, "codec", si.info.aud.fmt.encoding_name.ptr,
                   (int)si.info.aud.fmt.encoding_name.slen);
        }
    }
    emit(&b);
}

static void set_muted(pj_bool_t muted)
{
    state_lock();
    g.muted = muted;
    state_unlock();
    pjsua_conf_adjust_rx_level(0, muted ? 0.0f : 1.0f);
}

static void audio_call_setting(pjsua_call_setting *opt)
{
    pjsua_call_setting_default(opt);
    opt->aud_cnt = 1;
    opt->vid_cnt = 0;
    opt->txt_cnt = 0;
}

static void format_hdr_tokens(const pjsip_msg *msg, pjsip_hdr_e type,
                              char *out, size_t size)
{
    const pjsip_generic_array_hdr *hdr =
        (const pjsip_generic_array_hdr *)pjsip_msg_find_hdr(msg, type, NULL);
    size_t pos = 0;
    unsigned i;

    out[0] = '\0';
    for (; hdr;
         hdr = (const pjsip_generic_array_hdr *)pjsip_msg_find_hdr(
             msg, type, hdr->next))
    {
        for (i = 0; i < hdr->count; i++) {
            int n = snprintf(out + pos, size - pos, "%s%.*s",
                             pos ? "," : "",
                             (int)hdr->values[i].slen, hdr->values[i].ptr);
            if (n < 0 || pos + (size_t)n >= size) return;
            pos += (size_t)n;
        }
    }
}

static void on_incoming_call(pjsua_acc_id acc_id, pjsua_call_id call_id,
                             pjsip_rx_data *rdata)
{
    static const pj_str_t PAI = {"P-Asserted-Identity", 19};
    pjsua_call_info ci;
    pjsua_call_setting opt;
    pjsip_generic_string_hdr *pai;
    char number[sizeof(g.remote_number)], name[sizeof(g.remote_name)];
    char req_hdr[128], sup_hdr[128];
    const pjsip_rdata_sdp_info *sdp_info;
    unsigned med_cnt = 0;

    PJ_UNUSED_ARG(acc_id);
    if (pjsua_call_get_info(call_id, &ci) != PJ_SUCCESS) return;

    format_hdr_tokens(rdata->msg_info.msg, PJSIP_H_REQUIRE, req_hdr, sizeof(req_hdr));
    format_hdr_tokens(rdata->msg_info.msg, PJSIP_H_SUPPORTED, sup_hdr, sizeof(sup_hdr));
    sdp_info = pjsip_rdata_get_sdp_info(rdata);
    if (sdp_info && sdp_info->sdp) med_cnt = sdp_info->sdp->media_count;
    logf_(3, "call %d incoming: require=[%s] supported=[%s] sdp_media=%u",
          call_id, req_hdr, sup_hdr, med_cnt);

    /* IMS puts the trusted caller identity in P-Asserted-Identity. */
    pai = (pjsip_generic_string_hdr *)pjsip_msg_find_hdr_by_name(
        rdata->msg_info.msg, &PAI, NULL);
    if (pai) parse_party(&pai->hvalue, number, sizeof(number), name, sizeof(name));
    else number[0] = name[0] = '\0';
    if (!number[0])
        parse_party(&ci.remote_info, number, sizeof(number), name, sizeof(name));

    state_lock();
    if (g.call != PJSUA_INVALID_ID || g.dialing) {
        /* make_call returns before the outgoing INVITE is confirmed. A
         * competing INVITE during that window is glare, not call waiting.
         * Never take a PJSIP dialog lock while holding our state lock. */
        pjsua_call_id primary = g.call;
        pjsua_call_info active;
        state_unlock();
        pj_bool_t established = primary != PJSUA_INVALID_ID &&
            pjsua_call_get_info(primary, &active) == PJ_SUCCESS &&
            active.state == PJSIP_INV_STATE_CONFIRMED;
        state_lock();
        if (established && primary == g.call && !g.dialing && g.second_call == PJSUA_INVALID_ID) {
            pjsua_msg_data msg;
            pjsip_generic_string_hdr alert_hdr;
            pj_str_t alert_name = pj_str("Alert-Info");
            pj_str_t alert_val = pj_str("<urn:alert:service:call-waiting>");
            g.second_call = call_id;
            g.second_waiting = PJ_TRUE;
            g.second_elsewhere = PJ_FALSE;
            snprintf(g.second_number, sizeof(g.second_number), "%s", number);
            snprintf(g.second_name, sizeof(g.second_name), "%s", name);
            state_unlock();
            emit_call(call_id, &ci);
            audio_call_setting(&opt);
            pjsua_msg_data_init(&msg);
            pjsip_generic_string_hdr_init2(&alert_hdr, &alert_name, &alert_val);
            pj_list_push_back(&msg.hdr_list, &alert_hdr);
            pjsua_call_answer2(call_id, &opt, 180, NULL, &msg);
            waiting_beep_start();
            return;
        }
        {
            jb b;
            state_unlock();
            pjsua_call_answer(call_id, 486, NULL, NULL);
            jb_init(&b);
            jb_str(&b, "event", "busyReject", -1);
            jb_str(&b, "number", number, -1);
            jb_str(&b, "name", name, -1);
            emit(&b);
            return;
        }
    }

    g.call = call_id;
    g.recoveries = 0;
    g.answered_elsewhere = PJ_FALSE;
    snprintf(g.remote_number, sizeof(g.remote_number), "%s", number);
    snprintf(g.remote_name, sizeof(g.remote_name), "%s", name);
    state_unlock();
    emit_call(call_id, &ci);
    audio_call_setting(&opt);
    pjsua_call_answer2(call_id, &opt, 180, NULL, NULL);
    ring_start();
}

static void on_call_state(pjsua_call_id call_id, pjsip_event *e)
{
    pjsua_call_info ci;
    pj_bool_t is_primary, is_second;

    PJ_UNUSED_ARG(e);
    /* The first state change of an outgoing call arrives inside
     * pjsua_call_make_call(), before it has returned the call id. */
    state_lock();
    if (g.call == PJSUA_INVALID_ID && g.dialing) {
        state_unlock();
        if (pjsua_call_get_info(call_id, &ci) != PJ_SUCCESS || ci.role != PJSIP_ROLE_UAC) return;
        state_lock();
        if (g.call == PJSUA_INVALID_ID && g.dialing) g.call = call_id;
    }
    is_primary = (call_id == g.call);
    is_second = (call_id == g.second_call);
    state_unlock();
    if ((!is_primary && !is_second) || pjsua_call_get_info(call_id, &ci) != PJ_SUCCESS)
        return;

    logf_(3, "call %d %s state=%s code=%d (%.*s)",
          call_id,
          ci.role == PJSIP_ROLE_UAC ? "out" : "in",
          call_state_name(&ci),
          ci.last_status,
          (int)ci.last_status_text.slen, ci.last_status_text.ptr);

    switch (ci.state) {
    case PJSIP_INV_STATE_EARLY:
        /* 180 without early media: play ringback locally. */
        if (is_primary && ci.role == PJSIP_ROLE_UAC && ci.last_status == 180 &&
            audio_status(&ci, NULL, NULL) != PJSUA_CALL_MEDIA_ACTIVE)
        {
            ringback_start();
        }
        break;
    case PJSIP_INV_STATE_CONNECTING:
    case PJSIP_INV_STATE_CONFIRMED:
        if (is_primary) {
            ring_stop();
            ringback_stop();
        } else {
            waiting_beep_stop();
        }
        break;
    case PJSIP_INV_STATE_DISCONNECTED:
        if (is_primary) {
            ring_stop();
            ringback_stop();
        } else {
            waiting_beep_stop();
        }
        break;
    default:
        break;
    }

    if (is_primary && ci.state == PJSIP_INV_STATE_CONFIRMED &&
        audio_status(&ci, NULL, NULL) == PJSUA_CALL_MEDIA_ACTIVE)
        on_call_media_state(call_id);
    else
        emit_call(call_id, &ci);

    if (ci.state == PJSIP_INV_STATE_DISCONNECTED) {
        pjsua_call_id promoted = PJSUA_INVALID_ID;
        pj_bool_t promoted_waiting = PJ_FALSE;
        state_lock();
        if (g.call == call_id) {
            if (g.second_call != PJSUA_INVALID_ID) {
                /* Promote waiting or held secondary call into primary slot. */
                g.call = g.second_call;
                snprintf(g.remote_number, sizeof(g.remote_number), "%s", g.second_number);
                snprintf(g.remote_name, sizeof(g.remote_name), "%s", g.second_name);
                g.answered_elsewhere = g.second_elsewhere;
                promoted = g.call;
                promoted_waiting = g.second_waiting;
                g.second_call = PJSUA_INVALID_ID;
                g.second_waiting = PJ_FALSE;
                g.second_elsewhere = PJ_FALSE;
                g.second_number[0] = g.second_name[0] = '\0';
            } else {
                g.call = PJSUA_INVALID_ID;
                g.answered_elsewhere = PJ_FALSE;
                g.remote_number[0] = g.remote_name[0] = '\0';
            }
        } else if (g.second_call == call_id) {
            g.second_call = PJSUA_INVALID_ID;
            g.second_waiting = PJ_FALSE;
            g.second_elsewhere = PJ_FALSE;
            g.second_number[0] = g.second_name[0] = '\0';
        }
        state_unlock();
        if (promoted != PJSUA_INVALID_ID) {
            pjsua_call_info pci;
            if (promoted_waiting) {
                waiting_beep_stop();
                ring_start();
            }
            if (pjsua_call_get_info(promoted, &pci) == PJ_SUCCESS) {
                if (!promoted_waiting && audio_status(&pci, NULL, NULL) == PJSUA_CALL_MEDIA_LOCAL_HOLD)
                    pjsua_call_reinvite(promoted, PJSUA_CALL_UNHOLD, NULL);
                on_call_media_state(promoted);
            }
        } else if (is_primary) {
            set_muted(PJ_FALSE);
        }
    }
}

/* JUICE forks an incoming call to every registered device and cancels the
 * others once one answers, with "Reason: SIP;cause=200;text=\"Call completed
 * elsewhere\"" (RFC 3326). PJSIP reports the CANCEL here before the call
 * disconnects. */
static void on_call_tsx_state(pjsua_call_id call_id, pjsip_transaction *tsx,
                              pjsip_event *e)
{
    static const pj_str_t REASON = {"Reason", 6};
    pjsip_generic_string_hdr *reason;
    pjsip_msg *msg;
    char text[160];

    pj_bool_t ours;

    state_lock();
    ours = (call_id == g.call || call_id == g.second_call);
    state_unlock();
    if (!ours) return;

    if (e->type == PJSIP_EVENT_TSX_STATE &&
        (tsx->state == PJSIP_TSX_STATE_PROCEEDING ||
         tsx->state == PJSIP_TSX_STATE_COMPLETED ||
         tsx->state == PJSIP_TSX_STATE_CONFIRMED ||
         tsx->state == PJSIP_TSX_STATE_TERMINATED))
    {
        logf_(3, "call %d tsx %s %.*s state=%s code=%d",
              call_id,
              tsx->role == PJSIP_ROLE_UAC ? "uac" : "uas",
              (int)tsx->method.name.slen, tsx->method.name.ptr,
              pjsip_tsx_state_str(tsx->state),
              tsx->status_code);
    }

    if (tsx->role != PJSIP_ROLE_UAS ||
        tsx->method.id != PJSIP_CANCEL_METHOD ||
        e->type != PJSIP_EVENT_TSX_STATE ||
        e->body.tsx_state.type != PJSIP_EVENT_RX_MSG)
        return;
    msg = e->body.tsx_state.src.rdata->msg_info.msg;
    for (reason = (pjsip_generic_string_hdr *)pjsip_msg_find_hdr_by_name(msg, &REASON, NULL);
         reason;
         reason = (pjsip_generic_string_hdr *)pjsip_msg_find_hdr_by_name(msg, &REASON, reason->next))
    {
        int len = (int)reason->hvalue.slen < (int)sizeof(text) - 1 ? (int)reason->hvalue.slen
                                                                    : (int)sizeof(text) - 1;
        int i;
        for (i = 0; i < len; i++)
            text[i] = (char)pj_tolower((unsigned char)reason->hvalue.ptr[i]);
        text[len] = '\0';
        if (strstr(text, "cause=200") || strstr(text, "completed elsewhere")) {
            state_lock();
            if (g.call == call_id) g.answered_elsewhere = PJ_TRUE;
            else if (g.second_call == call_id) g.second_elsewhere = PJ_TRUE;
            state_unlock();
            break;
        }
    }
}

static void on_call_media_state(pjsua_call_id call_id)
{
    pjsua_call_info ci;
    pjsua_conf_port_id slot;
    unsigned med_idx = 0;
    pjsua_call_media_status status;
    pjsua_stream_info si;
    char local_buf[PJ_INET6_ADDRSTRLEN + 16] = "-";
    char rem_buf[PJ_INET6_ADDRSTRLEN + 16] = "-";
    pj_bool_t ours;

    state_lock();
    ours = (call_id == g.call || call_id == g.second_call);
    state_unlock();
    if (!ours || pjsua_call_get_info(call_id, &ci) != PJ_SUCCESS)
        return;

    status = audio_status(&ci, &slot, &med_idx);
    if (call_id == primary_call() && (ci.role == PJSIP_ROLE_UAC || ci.state >= PJSIP_INV_STATE_CONNECTING) &&
        (status == PJSUA_CALL_MEDIA_ACTIVE ||
         status == PJSUA_CALL_MEDIA_REMOTE_HOLD) && slot != PJSUA_INVALID_ID)
    {
        pj_status_t st_rx, st_tx;
        ring_stop();
        ringback_stop();
        st_rx = ensure_audio();
        if (st_rx != PJ_SUCCESS) {
            emit_audio_error("call audio", st_rx);
            retry_bridge();
            emit_call(call_id, &ci);
            return;
        }
        st_rx = pjsua_conf_connect(slot, 0);
        /* Never transmit the microphone during early media or remote hold. */
        if (ci.state >= PJSIP_INV_STATE_CONNECTING && status == PJSUA_CALL_MEDIA_ACTIVE)
            st_tx = pjsua_conf_connect(0, slot);
        else {
            pjsua_conf_disconnect(0, slot);
            st_tx = PJ_SUCCESS;
        }
        if (st_rx != PJ_SUCCESS) emit_audio_error("speaker connect", st_rx);
        if (st_tx != PJ_SUCCESS) emit_audio_error("microphone connect", st_tx);
        if (st_rx != PJ_SUCCESS || st_tx != PJ_SUCCESS) retry_bridge();
        else g.recoveries = 0;
    } else if (slot != PJSUA_INVALID_ID) {
        pjsua_conf_disconnect(0, slot);
        pjsua_conf_disconnect(slot, 0);
    }
    if (pjsua_call_get_stream_info(call_id, med_idx, &si) == PJ_SUCCESS &&
        si.type == PJMEDIA_TYPE_AUDIO)
    {
        if (pj_sockaddr_has_addr(&si.info.aud.local_addr))
            pj_sockaddr_print(&si.info.aud.local_addr, local_buf, sizeof(local_buf), 3);
        if (pj_sockaddr_has_addr(&si.info.aud.rem_addr))
            pj_sockaddr_print(&si.info.aud.rem_addr, rem_buf, sizeof(rem_buf), 3);
        logf_(3, "call %d media status=%d codec=%.*s pt=%u/%u dir=%d local=%s remote=%s",
              call_id, (int)status,
              (int)si.info.aud.fmt.encoding_name.slen,
              si.info.aud.fmt.encoding_name.ptr,
              si.info.aud.rx_pt, si.info.aud.tx_pt,
              (int)si.info.aud.dir, local_buf, rem_buf);
    } else {
        logf_(3, "call %d media status=%d", call_id, (int)status);
    }
    emit_call(call_id, &ci);
}

/* ------------------------------------------------------------------ */
/* Registration and transport                                         */
/* ------------------------------------------------------------------ */

static void emit_reg(const char *state, int code, const char *reason,
                     int reason_len, unsigned expires)
{
    jb b;
    jb_init(&b);
    jb_str(&b, "event", "reg", -1);
    jb_str(&b, "state", state, -1);
    jb_int(&b, "code", code);
    jb_str(&b, "reason", reason, reason_len);
    jb_int(&b, "expires", (long)expires);
    emit(&b);
}

static void on_reg_started2(pjsua_acc_id acc_id, pjsua_reg_info *info)
{
    PJ_UNUSED_ARG(info);
    if (acc_id == g.acc) emit_reg("registering", 0, "", 0, 0);
}

static void on_reg_state2(pjsua_acc_id acc_id, pjsua_reg_info *info)
{
    struct pjsip_regc_cbparam *p = info->cbparam;
    char err[160];

    if (acc_id != g.acc || !p) return;
    if (p->status != PJ_SUCCESS) {
        errstr(p->status, err, sizeof(err));
        emit_reg("failed", p->code, err, -1, 0);
    } else if (p->code / 100 == 2) {
        if (p->expiration < 1)
            emit_reg("unregistered", p->code, p->reason.ptr, (int)p->reason.slen, 0);
        else
            emit_reg("registered", p->code, p->reason.ptr, (int)p->reason.slen,
                     p->expiration);
    } else {
        emit_reg("failed", p->code, p->reason.ptr, (int)p->reason.slen, 0);
    }
}

static void on_transport_state(pjsip_transport *tp, pjsip_transport_state state,
                               const pjsip_transport_state_info *info)
{
    jb b;
    char err[160];
    pj_bool_t is_tls = (tp->flag & PJSIP_TRANSPORT_SECURE) != 0;

    if (!is_tls || tp->dir != PJSIP_TP_DIR_OUTGOING) return;

    if (state == PJSIP_TP_STATE_CONNECTED) {
        /* Chain verification is off because the router's certificate is
         * self-signed. Still insist it names the router, so the exception
         * covers that one certificate identity and nothing else. */
        const pjsip_tls_state_info *tls = (const pjsip_tls_state_info *)info->ext_info;
        const pj_ssl_cert_info *cert =
            (tls && tls->ssl_sock_info) ? tls->ssl_sock_info->remote_cert_info : NULL;
        if (g.tls_name[0] &&
            (!cert || pj_stricmp2(&cert->subject.cn, g.tls_name) != 0))
        {
            logf_(1, "TLS certificate does not name the router; closing");
            pjsip_transport_shutdown(tp);
            jb_init(&b);
            jb_str(&b, "event", "transport", -1);
            jb_str(&b, "state", "rejected", -1);
            jb_str(&b, "reason", "certificate-name-mismatch", -1);
            emit(&b);
            return;
        }
        jb_init(&b);
        jb_str(&b, "event", "transport", -1);
        jb_str(&b, "state", "connected", -1);
        emit(&b);
    } else if (state == PJSIP_TP_STATE_DISCONNECTED) {
        jb_init(&b);
        jb_str(&b, "event", "transport", -1);
        jb_str(&b, "state", "disconnected", -1);
        jb_str(&b, "reason", errstr(info->status, err, sizeof(err)), -1);
        emit(&b);
    }
}

static void teardown_account(void)
{
    if (g.acc != PJSUA_INVALID_ID) {
        pjsua_call_hangup_all();
        pjsua_acc_del(g.acc);
        g.acc = PJSUA_INVALID_ID;
    }
    if (g.tls != PJSUA_INVALID_ID) {
        pjsua_transport_close(g.tls, PJ_FALSE);
        g.tls = PJSUA_INVALID_ID;
    }
    g.pani[0] = '\0';
}

static void cmd_register(int id, pj_json_elem *a, pj_pool_t *pool)
{
    pjsua_transport_config tcfg;
    pjsua_acc_config cfg;
    pj_status_t status;
    pj_str_t proxy = jstr(a, "proxy");
    pj_str_t registrar = jstr(a, "registrar");
    pj_str_t identity = jstr(a, "identity");
    pj_str_t auth_user = jstr(a, "authUser");
    pj_str_t auth_realm = jstr(a, "authRealm");
    pj_str_t password = jstr(a, "password");
    pj_str_t instance = jstr(a, "instanceId");
    pj_str_t pani = jstr(a, "pani");
    pj_str_t local = jstr(a, "localAddress");
    pj_str_t tls_name = jstr(a, "tlsName");
    char *buf;
    int len;

    if (!proxy.slen || !registrar.slen || !identity.slen || !auth_user.slen ||
        !password.slen || !instance.slen)
    {
        reply_error(id, "register: missing required field");
        return;
    }
    teardown_account();
    copy_str(g.pani, sizeof(g.pani), &pani);
    copy_str(g.tls_name, sizeof(g.tls_name), &tls_name);
    len = snprintf(g.preferred_identity, sizeof(g.preferred_identity), "<%.*s>",
                   (int)identity.slen, identity.ptr);
    if (len < 0 || len >= (int)sizeof(g.preferred_identity))
        g.preferred_identity[0] = '\0';

    pjsua_transport_config_default(&tcfg);
    tcfg.port = 0;
    if (local.slen) {
        pj_strdup_with_null(pool, &tcfg.bound_addr, &local);
        pj_strdup_with_null(pool, &tcfg.public_addr, &local);
    }
    tcfg.tls_setting.verify_server = PJ_FALSE;
    tcfg.tls_setting.verify_client = PJ_FALSE;
    status = pjsua_transport_create(PJSIP_TRANSPORT_TLS, &tcfg, &g.tls);
    if (status != PJ_SUCCESS) {
        g.tls = PJSUA_INVALID_ID;
        reply_status(id, "TLS transport", status);
        return;
    }

    pjsua_acc_config_default(&cfg);
    pj_strdup_with_null(pool, &cfg.id, &identity);
    pj_strdup_with_null(pool, &cfg.reg_uri, &registrar);
    cfg.proxy_cnt = 1;
    pj_strdup_with_null(pool, &cfg.proxy[0], &proxy);

    cfg.cred_count = 1;
    if (auth_realm.slen) pj_strdup_with_null(pool, &cfg.cred_info[0].realm, &auth_realm);
    else cfg.cred_info[0].realm = pj_str("*");
    cfg.cred_info[0].scheme = pj_str("digest");
    pj_strdup_with_null(pool, &cfg.cred_info[0].username, &auth_user);
    cfg.cred_info[0].data_type = PJSIP_CRED_DATA_PLAIN_PASSWD;
    pj_strdup_with_null(pool, &cfg.cred_info[0].data, &password);

    /* RFC 5626 with Jio's bare-UUID instance id. The instance parameter and
     * MMTel tag are part of contact_params so INVITE and 200 OK Contacts carry
     * them; the RCS tags ride on REGISTER via reg_contact_params. See
     * patches/pjproject-2.17-jio.patch. */
    cfg.use_rfc5626 = PJ_TRUE;
    buf = (char *)pj_pool_alloc(pool, instance.slen + 3);
    len = snprintf(buf, instance.slen + 3, "<%.*s>", (int)instance.slen, instance.ptr);
    pj_strset(&cfg.rfc5626_instance_id, buf, len);
    buf = (char *)pj_pool_alloc(pool, instance.slen + sizeof(DIALOG_FEATURE_TAGS) + 32);
    len = snprintf(buf, instance.slen + sizeof(DIALOG_FEATURE_TAGS) + 32,
                   ";+sip.instance=\"<%.*s>\"%s",
                   (int)instance.slen, instance.ptr, DIALOG_FEATURE_TAGS);
    pj_strset(&cfg.contact_params, buf, len);
    cfg.reg_contact_params = pj_str(REG_FEATURE_TAGS);

    cfg.transport_id = g.tls;
    cfg.reg_timeout = (unsigned)jint(a, "expires", 3600);
    /* Retries are the main process's job: it must refresh credentials from
     * the router before every new attempt. */
    cfg.reg_retry_interval = 0;
    cfg.reg_first_retry_interval = 0;
    cfg.drop_calls_on_reg_fail = PJ_FALSE;
    cfg.allow_contact_rewrite = PJ_FALSE;
    cfg.allow_via_rewrite = PJ_FALSE;
    cfg.allow_sdp_nat_rewrite = PJ_FALSE;
    cfg.sip_stun_use = PJSUA_STUN_USE_DISABLED;
    cfg.media_stun_use = PJSUA_STUN_USE_DISABLED;
    cfg.mwi_enabled = PJ_FALSE;
    cfg.publish_enabled = PJ_FALSE;
    cfg.use_srtp = PJMEDIA_SRTP_DISABLED;

    cfg.rtp_cfg.port = (unsigned)jint(a, "rtpPort", 52000);
    cfg.rtp_cfg.port_range = 200;
    if (local.slen) {
        pj_strdup_with_null(pool, &cfg.rtp_cfg.bound_addr, &local);
        pj_strdup_with_null(pool, &cfg.rtp_cfg.public_addr, &local);
    }

    status = pjsua_acc_add(&cfg, PJ_TRUE, &g.acc);
    /* Do not keep the password in this short-lived pool longer than needed. */
    pj_bzero(cfg.cred_info[0].data.ptr, cfg.cred_info[0].data.slen);
    if (status != PJ_SUCCESS) {
        g.acc = PJSUA_INVALID_ID;
        teardown_account();
        reply_status(id, "account", status);
        return;
    }
    reply_simple(id);
}

/* ------------------------------------------------------------------ */
/* Commands                                                           */
/* ------------------------------------------------------------------ */

static void cmd_hello(int id)
{
    pjsua_codec_info codecs[32];
    unsigned i, count = PJ_ARRAY_SIZE(codecs);
    pj_ssl_cipher ciphers[PJ_SSL_SOCK_MAX_CIPHERS];
    unsigned cipher_count = PJ_ARRAY_SIZE(ciphers);
    pj_bool_t tls = PJ_FALSE;
    jb b;

#if PJSIP_HAS_TLS_TRANSPORT
    tls = pj_ssl_cipher_get_availables(ciphers, &cipher_count) == PJ_SUCCESS &&
          cipher_count > 0;
#endif
    reply_begin(&b, id, PJ_TRUE);
    jb_str(&b, "engine", ENGINE_VERSION, -1);
    jb_int(&b, "protocol", PROTOCOL_VERSION);
    jb_str(&b, "pjsip", pj_get_version(), -1);
    jb_bool(&b, "tls", tls);
    jb_open(&b, "codecs", '[');
    if (pjsua_enum_codecs(codecs, &count) == PJ_SUCCESS) {
        for (i = 0; i < count; i++) {
            if (codecs[i].priority == 0) continue;
            jb_str(&b, NULL, codecs[i].codec_id.ptr, (int)codecs[i].codec_id.slen);
        }
    }
    jb_close(&b, ']');
    emit(&b);
}

static void cmd_dial(int id, pj_json_elem *a, pj_pool_t *pool)
{
    pj_str_t uri_in = jstr(a, "uri"), number = jstr(a, "number");
    pj_str_t uri;
    pjsua_call_setting opt;
    pjsua_msg_data msg;
    pjsip_generic_string_hdr ppi;
    pj_str_t ppi_name = pj_str("P-Preferred-Identity");
    pj_str_t ppi_value;
    pjsua_call_id call_id = PJSUA_INVALID_ID;
    pj_status_t status;
    jb b;

    if (g.acc == PJSUA_INVALID_ID) { reply_error(id, "not registered"); return; }
    pj_strdup_with_null(pool, &uri, &uri_in);
    if (!uri.slen || pjsua_verify_sip_url(uri.ptr) != PJ_SUCCESS) {
        reply_error(id, "invalid number");
        return;
    }

    state_lock();
    if (g.call != PJSUA_INVALID_ID || g.dialing) {
        state_unlock();
        reply_error(id, "a call is already in progress");
        return;
    }
    copy_str(g.remote_number, sizeof(g.remote_number), &number);
    g.remote_name[0] = '\0';
    g.answered_elsewhere = PJ_FALSE;
    g.recoveries = 0;
    g.dialing = PJ_TRUE;
    state_unlock();

    audio_call_setting(&opt);
    pjsua_msg_data_init(&msg);
    if (g.preferred_identity[0]) {
        ppi_value = pj_str(g.preferred_identity);
        pjsip_generic_string_hdr_init2(&ppi, &ppi_name, &ppi_value);
        pj_list_push_back(&msg.hdr_list, &ppi);
    }

    status = ensure_audio();
    if (status == PJ_SUCCESS) status = pjsua_call_make_call(g.acc, &uri, &opt, NULL, &msg, &call_id);
    state_lock();
    g.dialing = PJ_FALSE;
    if (status != PJ_SUCCESS) {
        if (g.call == call_id) g.call = PJSUA_INVALID_ID;
        state_unlock();
        reply_status(id, "call", status);
        return;
    }
    /* on_call_state owns the slot, including synchronous disconnect. */
    state_unlock();
    reply_begin(&b, id, PJ_TRUE);
    jb_int(&b, "callId", call_id);
    emit(&b);
}

static void cmd_devices(int id)
{
    pjmedia_aud_dev_info info[64];
    unsigned i, count = PJ_ARRAY_SIZE(info);
    jb b;

    /* Pick up hot-plugged devices, but never interrupt active call audio. */
    if (!pjsua_snd_is_active() && !audio_needed()) {
        if (apply_devices(PJ_FALSE) != PJ_SUCCESS)
            logf_(2, "audio route temporarily unavailable");
    }
    if (pjsua_enum_aud_devs(info, &count) != PJ_SUCCESS) count = 0;

    reply_begin(&b, id, PJ_TRUE);
    jb_open(&b, "devices", '[');
    for (i = 0; i < count; i++) {
        jb_open(&b, NULL, '{');
        char label[sizeof(g.input_name)];
        device_label(label, sizeof(label), info, count, i);
        jb_str(&b, "name", label, -1);
        jb_int(&b, "inputs", (long)info[i].input_count);
        jb_int(&b, "outputs", (long)info[i].output_count);
#ifdef __APPLE__
        {
            const char *transport = NULL;
            int rate = 0;
            ca_device_meta(i, &transport, &rate);
            if (transport) jb_str(&b, "transport", transport, -1);
            if (rate > 0) jb_int(&b, "sampleRate", rate);
        }
#endif
        jb_close(&b, '}');
    }
    jb_close(&b, ']');
    jb_str(&b, "input", g.input_name, -1);
    jb_str(&b, "output", g.output_name, -1);
    emit(&b);
}

/* Report actual bridge edges, not just SDP negotiation or RTP arrival. */
static pj_bool_t feeds(pjsua_conf_port_id src, pjsua_conf_port_id dest)
{
    pjsua_conf_port_info info;
    if (src < 0 || dest < 0 || pjsua_conf_get_port_info(src, &info) != PJ_SUCCESS)
        return PJ_FALSE;
    for (unsigned i = 0; i < info.listener_cnt; ++i)
        if (info.listeners[i] == dest) return PJ_TRUE;
    return PJ_FALSE;
}

static void cmd_audio_status(int id)
{
    pjsua_call_info ci;
    pjsua_conf_port_id slot = PJSUA_INVALID_ID;
    jb b;
    pjsua_call_id call = primary_call();
    if (call != PJSUA_INVALID_ID && pjsua_call_get_info(call, &ci) == PJ_SUCCESS)
        audio_status(&ci, &slot, NULL);
    reply_begin(&b, id, PJ_TRUE);
    jb_bool(&b, "speaker", feeds(slot, 0));
    jb_bool(&b, "microphone", feeds(0, slot));
    jb_bool(&b, "ring", feeds(g.ring_slot, 0));
    jb_bool(&b, "active", pjsua_snd_is_active());
    jb_bool(&b, "fallback", g.fallback);
    emit(&b);
}

static void cmd_set_devices(int id, pj_json_elem *a)
{
    pj_status_t status;
    if (jfind(a, "input")) {
        pj_str_t v = jstr(a, "input");
        copy_str(g.input_name, sizeof(g.input_name), &v);
    }
    if (jfind(a, "output")) {
        pj_str_t v = jstr(a, "output");
        copy_str(g.output_name, sizeof(g.output_name), &v);
    }
    status = restore_audio();
    if (status != PJ_SUCCESS) { reply_status(id, "audio device", status); retry_bridge(); }
    else reply_simple(id);
}

static void cmd_meter(int id, pj_json_elem *a)
{
    pj_bool_t on = jbool(a, "on", PJ_FALSE);
    state_lock();
    pj_bool_t running = g.meter_on;
    state_unlock();
    if (on && !running && g.null_slot != PJSUA_INVALID_ID) {
        uintptr_t gen;
        pj_status_t status = ensure_audio();
        if (status == PJ_SUCCESS) status = pjsua_conf_connect(0, g.null_slot);
        if (status != PJ_SUCCESS) { reply_status(id, "microphone", status); return; }
        state_lock();
        g.meter_on = PJ_TRUE;
        g.meter_sampled = PJ_FALSE;
        gen = ++g.meter_gen;
        state_unlock();
        pjsua_schedule_timer2(&meter_tick, (void *)gen, 80);
    } else if (!on && running) {
        state_lock();
        g.meter_on = PJ_FALSE;
        g.meter_gen++;
        state_unlock();
        pjsua_conf_disconnect(0, g.null_slot);
    }
    reply_simple(id);
}

static void cmd_test_tone(int id)
{
    static const pjmedia_tone_desc tones[] = {
        {523, 0, 220, 30, 9000, 0},
        {659, 0, 220, 30, 9000, 0},
        {784, 0, 360, 100, 9000, 0},
    };
    uintptr_t gen;
    if (!g.test_port) { reply_error(id, "tone generator unavailable"); return; }
    state_lock();
    gen = ++g.test_tone_gen;
    state_unlock();
    tone_start(g.test_port, g.test_slot, tones, PJ_ARRAY_SIZE(tones), PJ_FALSE);
    pjsua_schedule_timer2(&test_tone_done, (void *)gen, 1200);
    reply_simple(id);
}

static pj_bool_t require_call(int id, pj_json_elem *a, pjsua_call_id *out_call)
{
    pjsua_call_id active, second;
    int call_id;
    state_lock();
    active = g.call;
    second = g.second_call;
    state_unlock();
    call_id = jint(a, "callId", active);
    if (call_id != PJSUA_INVALID_ID && (call_id == active || call_id == second)) {
        if (out_call) *out_call = (pjsua_call_id)call_id;
        return PJ_TRUE;
    }
    reply_error(id, "no such call");
    return PJ_FALSE;
}

static void detach_audio(pjsua_call_id cid)
{
    pjsua_call_info ci;
    pjsua_conf_port_id slot;
    if (pjsua_call_get_info(cid, &ci) != PJ_SUCCESS) return;
    audio_status(&ci, &slot, NULL);
    if (slot != PJSUA_INVALID_ID) {
        pjsua_conf_disconnect(0, slot);
        pjsua_conf_disconnect(slot, 0);
    }
}

static pj_bool_t swap_call_slots(pjsua_call_id primary, pjsua_call_id secondary, pj_bool_t waiting)
{
    pjsua_call_id tmp_id;
    char tmp_num[sizeof(g.remote_number)];
    char tmp_name[sizeof(g.remote_name)];
    pj_bool_t tmp_else;

    state_lock();
    if (g.call != primary || g.second_call != secondary) {
        state_unlock();
        return PJ_FALSE;
    }
    tmp_id = g.call;
    g.call = g.second_call;
    g.second_call = tmp_id;

    memcpy(tmp_num, g.remote_number, sizeof(tmp_num));
    memcpy(g.remote_number, g.second_number, sizeof(g.remote_number));
    memcpy(g.second_number, tmp_num, sizeof(g.second_number));

    memcpy(tmp_name, g.remote_name, sizeof(tmp_name));
    memcpy(g.remote_name, g.second_name, sizeof(g.remote_name));
    memcpy(g.second_name, tmp_name, sizeof(g.second_name));

    tmp_else = g.answered_elsewhere;
    g.answered_elsewhere = g.second_elsewhere;
    g.second_elsewhere = tmp_else;

    g.second_waiting = waiting;
    state_unlock();
    return PJ_TRUE;
}

/* Returns PJ_TRUE when the engine should shut down. */
static pj_bool_t handle_command(char *line, unsigned len)
{
    pj_pool_t *pool = pjsua_pool_create("cmd", 4096, 4096);
    pj_json_err_info err;
    pj_json_elem *root = pj_json_parse(pool, line, &len, &err);
    pj_str_t cmd;
    pj_status_t status = PJ_SUCCESS;
    pj_bool_t quit = PJ_FALSE;
    int id;

    if (!root || root->type != PJ_JSON_VAL_OBJ) {
        reply_error(0, "malformed JSON");
        pj_pool_release(pool);
        return PJ_FALSE;
    }
    id = jint(root, "id", 0);
    cmd = jstr(root, "cmd");

    if (pj_strcmp2(&cmd, "hello") == 0) {
        cmd_hello(id);
    } else if (pj_strcmp2(&cmd, "register") == 0) {
        cmd_register(id, root, pool);
    } else if (pj_strcmp2(&cmd, "unregister") == 0) {
        /* Keep the account so the un-REGISTER can answer its auth challenge;
         * on_reg_state2 reports the result. */
        if (g.acc != PJSUA_INVALID_ID) {
            pjsua_call_hangup_all();
            pjsua_acc_set_registration(g.acc, PJ_FALSE);
        }
        reply_simple(id);
    } else if (pj_strcmp2(&cmd, "dial") == 0) {
        cmd_dial(id, root, pool);
    } else if (pj_strcmp2(&cmd, "answer") == 0) {
        pjsua_call_id cid;
        if (require_call(id, root, &cid)) {
            pjsua_call_setting opt;
            pjsua_call_id prev_primary = PJSUA_INVALID_ID;
            pj_bool_t answering_waiting = PJ_FALSE;
            state_lock();
            if (cid == g.second_call && g.second_waiting) {
                answering_waiting = PJ_TRUE;
                prev_primary = g.call;
            }
            state_unlock();
            status = ensure_audio();
            if (status != PJ_SUCCESS) {
                reply_status(id, "answer audio", status);
                goto done;
            }
            if (answering_waiting) {
                status = pjsua_call_set_hold(prev_primary, NULL);
                if (status != PJ_SUCCESS) {
                    reply_status(id, "hold", status);
                    goto done;
                }
                waiting_beep_stop();
                if (!swap_call_slots(prev_primary, cid, PJ_FALSE)) {
                    if (primary_call() == prev_primary) pjsua_call_reinvite(prev_primary, PJSUA_CALL_UNHOLD, NULL);
                    reply_error(id, "call changed during answer");
                    goto done;
                }
                detach_audio(prev_primary);
            } else {
                ring_stop();
            }
            audio_call_setting(&opt);
            status = pjsua_call_answer2(cid, &opt, 200, NULL, NULL);
            if (status != PJ_SUCCESS) {
                if (answering_waiting && swap_call_slots(cid, prev_primary, PJ_TRUE)) {
                    pjsua_call_reinvite(prev_primary, PJSUA_CALL_UNHOLD, NULL);
                    on_call_media_state(prev_primary);
                    on_call_media_state(cid);
                    waiting_beep_start();
                } else if (primary_call() == cid) ring_start();
                reply_status(id, "answer", status);
            }
            else reply_simple(id);
        }
    } else if (pj_strcmp2(&cmd, "swap") == 0) {
        pjsua_call_id cur_primary, cur_second;
        pj_bool_t waiting;
        state_lock();
        cur_primary = g.call;
        cur_second = g.second_call;
        waiting = g.second_waiting;
        state_unlock();
        if (cur_primary == PJSUA_INVALID_ID || cur_second == PJSUA_INVALID_ID || waiting) {
            reply_error(id, "no held call to swap");
        } else {
            status = pjsua_call_set_hold(cur_primary, NULL);
            if (status != PJ_SUCCESS) {
                reply_status(id, "hold", status);
                goto done;
            }
            if (!swap_call_slots(cur_primary, cur_second, PJ_FALSE)) {
                if (primary_call() == cur_primary) pjsua_call_reinvite(cur_primary, PJSUA_CALL_UNHOLD, NULL);
                reply_error(id, "call changed during swap");
                goto done;
            }
            detach_audio(cur_primary);
            status = pjsua_call_reinvite(cur_second, PJSUA_CALL_UNHOLD, NULL);
            if (status != PJ_SUCCESS) {
                if (swap_call_slots(cur_second, cur_primary, PJ_FALSE)) {
                    pjsua_call_reinvite(cur_primary, PJSUA_CALL_UNHOLD, NULL);
                    on_call_media_state(cur_primary);
                    on_call_media_state(cur_second);
                }
                reply_status(id, "swap", status);
            }
            else reply_simple(id);
        }
    } else if (pj_strcmp2(&cmd, "hangup") == 0) {
        pjsua_call_id cid;
        if (require_call(id, root, &cid)) {
            pj_bool_t is_second;
            state_lock();
            is_second = (cid == g.second_call);
            state_unlock();
            if (is_second) waiting_beep_stop();
            else {
                ring_stop();
                ringback_stop();
            }
            status = pjsua_call_hangup(cid, 0, NULL, NULL);
            if (status != PJ_SUCCESS) reply_status(id, "hangup", status);
            else reply_simple(id);
        }
    } else if (pj_strcmp2(&cmd, "hold") == 0) {
        pjsua_call_id cid;
        if (require_call(id, root, &cid)) {
            if (jbool(root, "on", PJ_TRUE))
                status = pjsua_call_set_hold(cid, NULL);
            else
                status = pjsua_call_reinvite(cid, PJSUA_CALL_UNHOLD, NULL);
            if (status != PJ_SUCCESS) reply_status(id, "hold", status);
            else reply_simple(id);
        }
    } else if (pj_strcmp2(&cmd, "mute") == 0) {
        set_muted(jbool(root, "on", PJ_TRUE));
        reply_simple(id);
    } else if (pj_strcmp2(&cmd, "dtmf") == 0) {
        pjsua_call_id cid;
        if (require_call(id, root, &cid)) {
            pj_str_t digits = jstr(root, "digits");
            status = pjsua_call_dial_dtmf(cid, &digits);
            if (status != PJ_SUCCESS) reply_status(id, "dtmf", status);
            else reply_simple(id);
        }
    } else if (pj_strcmp2(&cmd, "audioStatus") == 0) {
        cmd_audio_status(id);
    } else if (pj_strcmp2(&cmd, "devices") == 0) {
        cmd_devices(id);
    } else if (pj_strcmp2(&cmd, "setDevices") == 0) {
        cmd_set_devices(id, root);
    } else if (pj_strcmp2(&cmd, "meter") == 0) {
        cmd_meter(id, root);
    } else if (pj_strcmp2(&cmd, "testTone") == 0) {
        cmd_test_tone(id);
    } else if (pj_strcmp2(&cmd, "quit") == 0) {
        reply_simple(id);
        quit = PJ_TRUE;
    } else {
        reply_error(id, "unknown command");
    }
done:
    pj_pool_release(pool);
    return quit;
}

/* ------------------------------------------------------------------ */
/* Startup                                                            */
/* ------------------------------------------------------------------ */

static void set_amr_fmtp(const char *codec, const char *mode_set)
{
    pj_str_t id = pj_str((char *)codec);
    pjmedia_codec_param param;

    if (pjsua_codec_get_param(&id, &param) != PJ_SUCCESS) return;
    param.setting.dec_fmtp.cnt = 2;
    param.setting.dec_fmtp.param[0].name = pj_str("octet-align");
    param.setting.dec_fmtp.param[0].val = pj_str("1");
    param.setting.dec_fmtp.param[1].name = pj_str("mode-set");
    param.setting.dec_fmtp.param[1].val = pj_str((char *)mode_set);
    param.setting.vad = 0;
    pjsua_codec_set_param(&id, &param);
}

static void setup_codecs(void)
{
    pjsua_codec_info codecs[32];
    unsigned i, count = PJ_ARRAY_SIZE(codecs);
    pj_str_t id;

    if (pjsua_enum_codecs(codecs, &count) == PJ_SUCCESS)
        for (i = 0; i < count; i++)
            pjsua_codec_set_priority(&codecs[i].codec_id, 0);

    pjsua_codec_set_priority(pj_cstr(&id, "AMR-WB/16000"), 255);
    pjsua_codec_set_priority(pj_cstr(&id, "AMR/8000"), 254);
    pjsua_codec_set_priority(pj_cstr(&id, "PCMU/8000"), 253);
    set_amr_fmtp("AMR-WB/16000", "0,1,2,3,4,5,6,7,8");
    set_amr_fmtp("AMR/8000", "0,1,2,3,4,5,6,7");
}

static pj_status_t engine_start(void)
{
    pjsua_config cfg;
    pjsua_logging_config log_cfg;
    pjsua_media_config media_cfg;
    pj_status_t status;

    status = pjsua_create();
    if (status != PJ_SUCCESS) return status;

    g.pool = pjsua_pool_create("engine", 4096, 4096);
    pj_mutex_create_recursive(g.pool, "out", &g.out_mutex);
    pj_mutex_create_recursive(g.pool, "state", &g.state_mutex);

    pjsua_config_default(&cfg);
    cfg.max_calls = 4;
    cfg.thread_cnt = 1;
    cfg.user_agent = pj_str(USER_AGENT);
    cfg.use_srtp = PJMEDIA_SRTP_DISABLED;
    cfg.cb.on_incoming_call = &on_incoming_call;
    cfg.cb.on_call_state = &on_call_state;
    cfg.cb.on_call_tsx_state = &on_call_tsx_state;
    cfg.cb.on_call_media_state = &on_call_media_state;
    cfg.cb.on_reg_started2 = &on_reg_started2;
    cfg.cb.on_reg_state2 = &on_reg_state2;
    cfg.cb.on_transport_state = &on_transport_state;

    pjsua_logging_config_default(&log_cfg);
    log_cfg.msg_logging = PJ_FALSE;
    log_cfg.level = getenv("JIOJOIN_ENGINE_VERBOSE") ? 4 : 3;
    log_cfg.console_level = log_cfg.level;
    log_cfg.decor = PJ_LOG_HAS_SENDER;
    log_cfg.cb = &log_cb;

    pjsua_media_config_default(&media_cfg);
    media_cfg.clock_rate = CLOCK_RATE;
    media_cfg.snd_clock_rate = 0;
    media_cfg.channel_count = 1;
    media_cfg.no_vad = PJ_TRUE;
    media_cfg.ec_tail_len = EC_TAIL_MS;
    media_cfg.snd_auto_close_time = 1;
    media_cfg.enable_ice = PJ_FALSE;

    status = pjsua_init(&cfg, &log_cfg, &media_cfg);
    if (status != PJ_SUCCESS) return status;

    status = pjsip_endpt_register_module(pjsua_get_pjsip_endpt(), &mod_pani);
    if (status != PJ_SUCCESS) return status;

    status = pjsua_start();
    if (status != PJ_SUCCESS) return status;

    setup_codecs();
    tone_create("ring", &g.ring_port, &g.ring_slot);
    tone_create("ringback", &g.ringback_port, &g.ringback_slot);
    tone_create("waiting", &g.waiting_port, &g.waiting_slot);
    tone_create("test", &g.test_port, &g.test_slot);
    g.null_slot = PJSUA_INVALID_ID;
    if (pjmedia_null_port_create(g.pool, CLOCK_RATE, 1, SAMPLES_PER_FRAME, 16,
                                 &g.null_port) == PJ_SUCCESS)
    {
        pjsua_conf_add_port(g.pool, g.null_port, &g.null_slot);
    }
    /* Tests and headless machines run without touching real audio hardware. */
    if (getenv("JIOJOIN_ENGINE_NULL_AUDIO")) pjsua_set_null_snd_dev();
    else apply_devices(PJ_FALSE);
    if (pjmedia_event_mgr_instance()) {
        pjmedia_event_subscribe(NULL, &on_aud_dev_event, NULL, NULL);
    }
#ifdef __APPLE__
    ca_listen_start();
#endif
    return PJ_SUCCESS;
}

#ifdef __APPLE__
/* Run device enumeration, JSON commands, SIP and route timers on the one
 * PJSUA worker. Never refresh the PJMEDIA factory concurrently with open. */
struct command { char *line; unsigned len; pj_sem_t *done; pj_bool_t quit; };
static void run_command(void *arg)
{
    struct command *cmd = arg;
    cmd->quit = handle_command(cmd->line, cmd->len);
    pj_sem_post(cmd->done);
}
#endif

int main(int argc, char **argv)
{
    static char line[MAX_LINE];
    pj_status_t status;
    char err[160];
    jb b;
    int out_fd;

    if (argc > 1 && strcmp(argv[1], "--version") == 0) {
        printf("jiojoin-engine %s (protocol %d)\n", ENGINE_VERSION, PROTOCOL_VERSION);
        return 0;
    }

    /* Reserve the real stdout for protocol messages; anything a library
     * prints to stdout goes to stderr instead. */
    fflush(stdout);
    out_fd = dup(1);
    g.out = out_fd >= 0 ? fdopen(out_fd, "w") : NULL;
    if (!g.out) return 2;
    dup2(2, 1);
#ifndef _WIN32
    signal(SIGPIPE, SIG_IGN);
#endif

    g.acc = PJSUA_INVALID_ID;
    g.tls = PJSUA_INVALID_ID;
    g.call = PJSUA_INVALID_ID;
    g.second_call = PJSUA_INVALID_ID;
    pj_log_set_log_func(&log_cb);
    pj_log_set_level(3);

    status = engine_start();
    if (status != PJ_SUCCESS) {
        jb_init(&b);
        jb_str(&b, "event", "fatal", -1);
        jb_str(&b, "error", errstr(status, err, sizeof(err)), -1);
        emit(&b);
        return 1;
    }

    jb_init(&b);
    jb_str(&b, "event", "ready", -1);
    jb_int(&b, "protocol", PROTOCOL_VERSION);
    jb_str(&b, "engine", ENGINE_VERSION, -1);
    emit(&b);

    /* stdin closing means the parent went away: shut down cleanly so the
     * registration is removed and no orphan keeps the microphone. */
#ifdef __APPLE__
    struct command cmd = { .line = line };
    if (pj_sem_create(g.pool, "cmd", 0, 1, &cmd.done) != PJ_SUCCESS) return 2;
#endif
    while (fgets(line, sizeof(line), stdin)) {
        size_t len = strlen(line);
        pj_bool_t quit;
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r'))
            line[--len] = '\0';
        if (len == 0) continue;
#ifdef __APPLE__
        cmd.len = (unsigned)len;
        if (pjsua_schedule_timer2(&run_command, &cmd, 0) != PJ_SUCCESS) break;
        pj_sem_wait(cmd.done);
        quit = cmd.quit;
#else
        quit = handle_command(line, (unsigned)len);
#endif
        /* Scrub raw command JSON so SIP passwords never linger in BSS. */
        pj_bzero(line, sizeof(line));
        if (quit) break;
    }

    state_lock();
    g.meter_on = PJ_FALSE;
    state_unlock();
#ifdef __APPLE__
    pj_sem_destroy(cmd.done);
    ca_listen_stop();
#endif
    pjsua_call_hangup_all();
    pjsua_destroy();
    return 0;
}
