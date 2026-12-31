#pragma once

/**
 * Shows the last failure before this start, and keeps track of new ones.
 * Call it once, after nvs_flash_init().
 */
void last_failure_start(void);
