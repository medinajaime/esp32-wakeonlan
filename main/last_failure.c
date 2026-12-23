/**
 * Remembers the last error and why the ESP32 restarted, and shows them at the
 * next start. The log is only sent over USB, so without this nobody sees what
 * went wrong while no computer was connected.
 */

#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "esp_attr.h"
#include "esp_log.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "nvs.h"

#include "last_failure.h"

#define RTC_MAGIC        0x4c464149
#define ERROR_SIZE       160
#define FAILURE_SIZE     256
#define CHECK_PERIOD_S   60
#define SAVE_PERIOD_S    600  /* Limits flash wear when errors keep coming */
#define SAME_FAILURE_S   2    /* The first error is the cause, the next ones follow from it */

static const char *TAG = "last_failure";

/* Survives restarts and crashes, but not a power cycle, so it is also saved in NVS */
static RTC_NOINIT_ATTR struct {
    uint32_t magic;
    uint32_t uptime_s;
    uint32_t error_time_s;
    char     error[ERROR_SIZE];
} s_rtc;

static SemaphoreHandle_t s_lock;
static char              s_line[ERROR_SIZE + 24];
static char              s_failure[FAILURE_SIZE];
static bool              s_unsaved;

static uint32_t uptime_s(void)
{
    return (uint32_t)(esp_timer_get_time() / 1000000);
}

/* Turns "E (1234) tag: message" into "tag: message", or returns NULL to ignore it */
static char *find_error(char *line)
{
    char *text = strstr(line, ") ");
    if (!text) {
        return NULL;
    }
    text += 2;
    text[strcspn(text, "\033\r\n")] = '\0';

    /* Direct connections often fail, and the relay is used instead */
    if (strncmp(text, "ts_disco:", 9) == 0 || strstr(text, ": ---")) {
        return NULL;
    }
    /* Keep the cause instead of "... after 20 retries, restarting..." */
    if (s_rtc.error[0] && strstr(text, "restarting")) {
        return NULL;
    }
    return text;
}

/* Sees every log line, and keeps the errors */
static int log_hook(const char *format, va_list args)
{
    const char *start = format;
    if (*start == '\033') {  /* Skip the color */
        start += strcspn(start, "m");
        start += (*start == 'm');
    }

    if (strncmp(start, "E (", 3) == 0 && !xPortInIsrContext() &&
        xSemaphoreTake(s_lock, 0) == pdTRUE) {
        uint32_t now = uptime_s();
        s_rtc.uptime_s = now;
        if (!s_rtc.error[0] || now - s_rtc.error_time_s >= SAME_FAILURE_S) {
            va_list copy;
            va_copy(copy, args);
            vsnprintf(s_line, sizeof(s_line), format, copy);
            va_end(copy);

            char *text = find_error(s_line);
            if (text) {
                strlcpy(s_rtc.error, text, sizeof(s_rtc.error));
                s_rtc.error_time_s = now;
                s_unsaved = true;
            }
        }
        xSemaphoreGive(s_lock);
    }
    return vprintf(format, args);
}

static void save_failure(void)
{
    static char saved[FAILURE_SIZE];
    size_t size = sizeof(saved);
    nvs_handle_t nvs;
    if (nvs_open("wol", NVS_READWRITE, &nvs) == ESP_OK) {
        /* Don't wear out the flash when it keeps restarting for the same reason */
        bool same = nvs_get_str(nvs, "last_failure", saved, &size) == ESP_OK &&
                    strcmp(saved, s_failure) == 0;
        if (!same && nvs_set_str(nvs, "last_failure", s_failure) == ESP_OK) {
            nvs_commit(nvs);
        }
        nvs_close(nvs);
    }
}

static void check_failure(void *arg)
{
    static uint32_t last_save_s = 0;
    uint32_t now = uptime_s();
    bool save = false;

    xSemaphoreTake(s_lock, portMAX_DELAY);
    s_rtc.uptime_s = now;
    if (s_unsaved && (last_save_s == 0 || now - last_save_s >= SAVE_PERIOD_S)) {
        snprintf(s_failure, sizeof(s_failure), "%s (%lu min after it started)",
                 s_rtc.error, (unsigned long)(s_rtc.error_time_s / 60));
        s_unsaved = false;
        last_save_s = now;
        save = true;
    }
    xSemaphoreGive(s_lock);

    if (save) {
        save_failure();
    }
}

/* Returns NULL if it was just plugged in or reset */
static const char *restart_reason(void)
{
    switch (esp_reset_reason()) {
    case ESP_RST_SW:       return "Restarted itself";
    case ESP_RST_PANIC:    return "Crashed";
    case ESP_RST_INT_WDT:
    case ESP_RST_TASK_WDT:
    case ESP_RST_WDT:      return "Froze";
    case ESP_RST_BROWNOUT: return "Not enough power (try another power supply or cable)";
    default:               return NULL;
    }
}

void last_failure_start(void)
{
    const char *reason = restart_reason();
    if (reason) {
        int len = snprintf(s_failure, sizeof(s_failure), "%s", reason);
        if (s_rtc.magic == RTC_MAGIC) {
            s_rtc.error[ERROR_SIZE - 1] = '\0';
            len += snprintf(s_failure + len, sizeof(s_failure) - len, " after %lu min",
                            (unsigned long)(s_rtc.uptime_s / 60));
            if (s_rtc.error[0]) {
                snprintf(s_failure + len, sizeof(s_failure) - len, ". Last error: %s", s_rtc.error);
            }
        }
        save_failure();
    } else {
        nvs_handle_t nvs;
        if (nvs_open("wol", NVS_READONLY, &nvs) == ESP_OK) {
            size_t size = sizeof(s_failure);
            if (nvs_get_str(nvs, "last_failure", s_failure, &size) != ESP_OK) {
                s_failure[0] = '\0';
            }
            nvs_close(nvs);
        }
    }
    if (s_failure[0]) {
        ESP_LOGW(TAG, "Last failure: %s", s_failure);
    }

    memset(&s_rtc, 0, sizeof(s_rtc));
    s_rtc.magic = RTC_MAGIC;

    s_lock = xSemaphoreCreateMutex();
    const esp_timer_create_args_t timer = { .callback = check_failure, .name = TAG };
    esp_timer_handle_t handle;
    if (s_lock && esp_timer_create(&timer, &handle) == ESP_OK) {
        esp_timer_start_periodic(handle, CHECK_PERIOD_S * 1000000ULL);
        esp_log_set_vprintf(log_hook);
    }
}
