#ifndef LUMABAR_MACOS_UI_H
#define LUMABAR_MACOS_UI_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

typedef struct {
    int32_t  mode_id;
    uint32_t width;
    uint32_t height;
    uint32_t refresh_rate;
    bool     hidpi;
    bool     is_current;
    char    *label;
} CDisplayMode;

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t refresh_rate;
    bool     hidpi;
    char    *label;
} CFavoriteMode;

typedef struct {
    uint32_t       display_id;
    char          *uuid;
    char          *name;
    bool           is_builtin;
    bool           is_main;
    bool           ddc_available;
    bool           ddc_enabled;
    bool           supports_hdr;
    bool           hdr_enabled;
    int32_t        rotation;          /* 0, 90, 180, 270 */
    float          brightness;        /* -0.5 .. 1.0 (negative = sub-zero night dimming) */
    float          contrast_ddc;      /* < 0 if unknown */
    float          volume_ddc;        /* < 0 if unknown */
    float          ddc_gain_r;        /* < 0 if unknown */
    float          ddc_gain_g;        /* < 0 if unknown */
    float          ddc_gain_b;        /* < 0 if unknown */
    float          lut_contrast;      /* -0.5 .. 0.5 */
    float          lut_gain;          /* -0.5 .. 0.5 */
    float          lut_gamma;         /* -0.5 .. 0.5 */
    float          lut_temperature;   /* -0.5 .. 0.5 */
    bool           dim_on_lock;
    bool           protect_mode;
    bool           wallpaper_enabled;
    char          *wallpaper_path;    /* NULL if none */
    float          wallpaper_volume;  /* 0.0 .. 1.0 */
    float          wallpaper_rate;    /* 0.25 .. 2.0 */
    uint8_t        wallpaper_fill;    /* 0 = Fill, 1 = Fit */
    char          *current_mode_label;
    int32_t        current_mode_id;
    bool           current_is_hidpi;
    bool           has_hidpi_modes;
    bool           has_lodpi_modes;
    bool           current_mode_is_favorite;
    size_t         mode_count;
    CDisplayMode  *modes;
    size_t         favorite_count;
    CFavoriteMode *favorites;
} CDisplayState;

typedef struct {
    size_t         display_count;
    CDisplayState *displays;
    bool           pause_on_fullscreen;
    bool           pause_on_battery;
    bool           pause_on_lock;
    bool           intercept_media_keys;
    bool           show_osd;
    bool           sync_brightness;
    bool           wallpapers_paused;
    bool           is_on_battery;
    bool           screen_locked;
} CEngineSnapshot;

typedef struct {
    bool  ok;
    char *message;
} CActionResult;

typedef struct {
    bool  ok;
    float value;
    char *display_name;
    bool  show_osd;
} CStepResult;

/* Implemented in Rust (src/bridge.rs) */
CEngineSnapshot *lumabar_get_snapshot(void);
void             lumabar_free_snapshot(CEngineSnapshot *snap);
void             lumabar_refresh_displays(bool apply_saved);
void             lumabar_probe_ddc(void);

CActionResult    lumabar_set_brightness(uint32_t display_id, float value);
CActionResult    lumabar_set_ddc_contrast(uint32_t display_id, float value);
CActionResult    lumabar_set_ddc_volume(uint32_t display_id, float value);
CActionResult    lumabar_set_ddc_rgb_gain(uint32_t display_id, float r, float g, float b);
CActionResult    lumabar_set_ddc_input(uint32_t display_id, uint16_t input_code);
CActionResult    lumabar_set_ddc_power_standby(uint32_t display_id);
CActionResult    lumabar_set_hdr(uint32_t display_id, bool enabled);
CActionResult    lumabar_set_rotation(uint32_t display_id, int32_t degrees);
CActionResult    lumabar_make_main_display(uint32_t display_id);
CActionResult    lumabar_set_color_lut(uint32_t display_id, float contrast, float gain, float gamma, float temperature);
CActionResult    lumabar_apply_preset(uint32_t display_id, uint32_t preset_id);

CActionResult    lumabar_set_mode_by_id(uint32_t display_id, int32_t mode_id);
CActionResult    lumabar_set_mode_spec(uint32_t display_id, uint32_t width, uint32_t height, uint32_t refresh_rate, bool hidpi);
CActionResult    lumabar_set_hidpi(uint32_t display_id, bool enable_hidpi);
CActionResult    lumabar_toggle_favorite_current_mode(uint32_t display_id);
CActionResult    lumabar_set_display_flags(uint32_t display_id, bool dim_on_lock, bool protect_mode, bool ddc_enabled);

CActionResult    lumabar_set_wallpaper(uint32_t display_id, const char *path);
CActionResult    lumabar_set_wallpaper_options(uint32_t display_id, bool enabled, uint8_t fill, float rate, float volume);
void             lumabar_set_global_options(bool pause_fullscreen, bool pause_battery, bool pause_lock, bool intercept_keys, bool show_osd, bool sync_brightness, bool manual_paused);

void             lumabar_on_screen_locked(bool locked);
CStepResult      lumabar_step_brightness(uint32_t display_id, float delta);
CStepResult      lumabar_step_ddc_volume(uint32_t display_id, float delta);
CActionResult    lumabar_import_betterdisplay(void);
void             lumabar_free_string(char *s);

/* Implemented in Objective-C (src/macos_ui.m) */
void lumabar_run_app(void);

#endif
