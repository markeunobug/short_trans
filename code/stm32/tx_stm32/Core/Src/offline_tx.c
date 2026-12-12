#include "offline_tx.h"
#include "fsk_tx.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define JOURNAL_ADDRESS (FLASH_BASE + 126U * 1024U)
#define JOURNAL_WORDS (FLASH_PAGE_SIZE / 8U)
#define CHECKPOINT_STEP 128U
#define FINAL_BIT 0x80000000UL
#define SHORT_JOURNAL_BIT 0x80000000UL /* Only in the journal target word. */
#define MAX_FRAMES 30000U
/* At 100 bit/s a maximum-size V2 DATA frame plus silence takes < 7 s. */
#define FRAME_TIMEOUT_MS 8000U

static uint32_t trial, target, finished, saved, gap, due, frame_deadline, dma_errors;
static unsigned journal_index;
static bool active, pending, auxiliary, stop_requested, exact, storage_error;
static volatile bool reading_journal, journal_ecc;
static bool short_trial;
static const char *tx_error = "none";

bool offline_tx_journal_ecc(void)
{
    if (!reading_journal || !__HAL_FLASH_GET_FLAG(FLASH_FLAG_ECCD)) return false;
    const uint32_t ecc = FLASH->ECCR;
    const uint32_t address = FLASH_BASE + (ecc & FLASH_ECCR_ADDR_ECC);
    if ((ecc & FLASH_ECCR_SYSF_ECC) != 0U ||
        address < JOURNAL_ADDRESS || address >= JOURNAL_ADDRESS + FLASH_PAGE_SIZE)
        return false;
    __HAL_FLASH_CLEAR_FLAG(FLASH_FLAG_ECCD | FLASH_FLAG_ECCC);
    journal_ecc = true;
    return true;
}

static bool read_word(unsigned index, uint32_t *value)
{
    const volatile uint32_t *address = (const volatile uint32_t *)(JOURNAL_ADDRESS + 8U * index);
    /* A previous correction can leave ADDR_ECC latched to another address. */
    __HAL_FLASH_CLEAR_FLAG(FLASH_FLAG_ECCC);
    journal_ecc = false;
    reading_journal = true;
    __DSB();
    const uint32_t data = address[0];
    const uint32_t inverse = address[1];
    __DSB();
    __ISB();
    reading_journal = false;
    *value = data;
    return !journal_ecc && inverse == ~data;
}

static bool append_word(uint32_t value)
{
    bool ok = false;
    if (journal_index >= JOURNAL_WORDS || HAL_FLASH_Unlock() != HAL_OK) return false;
    __HAL_FLASH_CLEAR_FLAG(FLASH_FLAG_SR_ERRORS);
    if (HAL_FLASH_Program(FLASH_TYPEPROGRAM_DOUBLEWORD, JOURNAL_ADDRESS + 8U * journal_index,
                          ((uint64_t)(~value) << 32) | value) == HAL_OK) {
        uint32_t check;
        ok = read_word(journal_index, &check) && check == value;
    }
    ++journal_index;
    (void)HAL_FLASH_Lock();
    return ok;
}

static bool new_journal(uint32_t id, uint32_t count)
{
    FLASH_EraseInitTypeDef erase = {0};
    uint32_t failed_page;
    erase.TypeErase = FLASH_TYPEERASE_PAGES;
    erase.Banks = FLASH_BANK_1;
    erase.Page = (JOURNAL_ADDRESS - FLASH_BASE) / FLASH_PAGE_SIZE;
    erase.NbPages = 1U;
    if (HAL_FLASH_Unlock() != HAL_OK) return false;
    __HAL_FLASH_CLEAR_FLAG(FLASH_FLAG_SR_ERRORS);
    const bool erased = HAL_FLASHEx_Erase(&erase, &failed_page) == HAL_OK;
    (void)HAL_FLASH_Lock();
    journal_index = 0;
    return erased && append_word(id) && append_word(count);
}

void offline_tx_init(void)
{
    uint32_t id, count, word;
    if (!read_word(0U, &id) || !read_word(1U, &count) || id == 0U) return;
    const bool saved_short = (count & SHORT_JOURNAL_BIT) != 0U;
    count &= ~SHORT_JOURNAL_BIT;
    if (count == 0U || count > MAX_FRAMES || (saved_short && id > UINT16_MAX)) return;
    short_trial = saved_short;
    trial = id;
    target = count;
    for (unsigned i = 2U; i < JOURNAL_WORDS; ++i) {
        if (!read_word(i, &word)) continue;
        const uint32_t completed = word & ~FINAL_BIT;
        if (completed < saved || completed > target) continue;
        saved = completed;
        exact = (word & FINAL_BIT) != 0U;
        if (exact) break;
    }
    finished = saved;
}

static void payload_for(uint8_t payload[32])
{
    for (unsigned i = 0; i < 4U; ++i) {
        payload[i] = (uint8_t)(trial >> (24U - 8U * i));
        payload[4U + i] = (uint8_t)(finished >> (24U - 8U * i));
    }
    const unsigned pattern = finished % 8U;
    for (unsigned i = 0; i < 24U; ++i) {
        switch (pattern) {
        case 0: payload[8U + i] = 0x00U; break;
        case 1: payload[8U + i] = 0xFFU; break;
        case 2: payload[8U + i] = i % 2U == 0U ? 0xAAU : 0x55U; break;
        case 3: payload[8U + i] = i % 2U == 0U ? 0x55U : 0xAAU; break;
        case 4: payload[8U + i] = (uint8_t)i; break;
        case 5: payload[8U + i] = (uint8_t)(255U - i); break;
        case 6: payload[8U + i] = (uint8_t)(1U << (i % 8U)); break;
        default: payload[8U + i] = (uint8_t)(i * 73U + 41U); break;
        }
    }
}

static void close_trial(void)
{
    active = false;
    exact = append_word(finished | FINAL_BIT);
    if (exact) saved = finished;
    else storage_error = true;
}

static void abort_trial(const char *error)
{
    (void)FskTx_Stop();
    active = false;
    pending = false;
    tx_error = error;
}

void offline_tx_service(void)
{
    if (!active) return;
    FskTx_Status status;
    FskTx_GetStatus(&status);
    if (pending) {
        if (!status.stream_ready || status.dma_error_count != dma_errors ||
            status.last_error != FSK_TX_OK) {
            abort_trial("dma");
            return;
        }
        if (status.running) {
            if ((int32_t)(HAL_GetTick() - frame_deadline) >= 0) abort_trial("timeout");
            return;
        }
        /* The waveform renderer clears running after rendering post-frame
         * silence, which is longer than the DMA buffer. */
        pending = false;
        if (!auxiliary) {
            ++finished;
            if (finished == target || stop_requested) {
                close_trial();
                return;
            }
            if (finished % CHECKPOINT_STEP == 0U) {
                if (!append_word(finished)) {
                    storage_error = true;
                    active = false;
                    return;
                }
                saved = finished;
            }
        }
        due = HAL_GetTick() + gap;
    }
    if (stop_requested) {
        close_trial();
        return;
    }
    if ((int32_t)(HAL_GetTick() - due) < 0) return;

    uint8_t payload[32];
    size_t payload_size = sizeof payload;
    if (short_trial) {
        payload[0] = (uint8_t)(trial >> 8U);
        payload[1] = (uint8_t)trial;
        payload[2] = (uint8_t)(finished >> 8U);
        payload[3] = (uint8_t)finished;
        payload_size = 4U;
    } else {
        payload_for(payload);
    }
    auxiliary = !short_trial && status.time_base_pending != 0U;
    dma_errors = status.dma_error_count;
    if (FskTx_SetPayload(payload, payload_size) != FSK_TX_OK ||
        FskTx_SetFrameMetadata(FSK_TX_PROTOCOL_VERSION_TIME, FSK_TX_FRAME_TYPE_DATA,
                               (uint8_t)finished) != FSK_TX_OK ||
        (short_trial ? FskTx_StartShort() : FskTx_Start()) != FSK_TX_OK) {
        abort_trial("start");
        return;
    }
    pending = true;
    frame_deadline = HAL_GetTick() + FRAME_TIMEOUT_MS;
}

static bool start_args(const char *text, uint32_t args[4])
{
    for (unsigned i = 0; i < 4U; ++i) {
        while (*text == ' ') ++text;
        if (*text < '0' || *text > '9') return false;
        char *end;
        errno = 0;
        const unsigned long n = strtoul(text, &end, 10);
        if (errno == ERANGE || n > UINT32_MAX || (*end != ' ' && *end != '\0'))
            return false;
        args[i] = (uint32_t)n;
        text = end;
    }
    return *text == '\0';
}

bool offline_tx_command(const char *line, char *reply, size_t size)
{
    if (strncmp(line, "TRIAL ", 6U) != 0) {
        if (!active || strcmp(line, "STATUS") == 0 || strcmp(line, "HELP") == 0 ||
            strcmp(line, "PING") == 0) return false;
        snprintf(reply, size, "ERR TRIAL ACTIVE\r\n");
        return true;
    }
    if (strcmp(line, "TRIAL STATUS") == 0) {
        uint32_t upper = saved + CHECKPOINT_STEP;
        if (upper > target) upper = target;
        if (exact) upper = saved;
        snprintf(reply, size,
                 "OK TRIAL STATUS trial=%lu target=%lu sent=%lu saved=%lu upper=%lu exact=%u active=%u error=%u version=%u tx_error=%s\r\n",
                 (unsigned long)trial, (unsigned long)target, (unsigned long)finished,
                 (unsigned long)saved, (unsigned long)upper, exact, active,
                 storage_error || strcmp(tx_error, "none") != 0,
                 short_trial ? 3U : 2U, tx_error);
        return true;
    }
    if (strcmp(line, "TRIAL STOP") == 0) {
        stop_requested = active;
        snprintf(reply, size, "OK TRIAL STOP\r\n");
        return true;
    }
    uint32_t args[4];
    const bool short_requested = strncmp(line, "TRIAL START3 ", 13U) == 0;
    if ((!short_requested && strncmp(line, "TRIAL START ", 12U) != 0) ||
        !start_args(line + (short_requested ? 13U : 12U), args) ||
        (short_requested && args[0] > UINT16_MAX) || args[0] == 0U || args[1] == 0U || args[1] > MAX_FRAMES ||
        args[2] > 60000U || args[3] > 3600000U) {
        snprintf(reply, size, "ERR TRIAL ARGUMENT\r\n");
        return true;
    }
    FskTx_Status status;
    FskTx_GetStatus(&status);
    if (active || status.running) {
        snprintf(reply, size, "ERR TRIAL BUSY\r\n");
    } else if (trial == args[0]) {
        snprintf(reply, size, "ERR TRIAL ID_REUSED\r\n");
    } else if (!status.stream_ready) {
        snprintf(reply, size, "ERR TRIAL TX_DMA\r\n");
    } else if (FskTx_SelectModulation(FSK_TX_MODULATION_FSK) != FSK_TX_OK ||
               FskTx_SelectMode(FSK_TX_MODE_PACKET) != FSK_TX_OK) {
        snprintf(reply, size, "ERR TRIAL TX\r\n");
    } else if (!new_journal(args[0], args[1] | (short_requested ? SHORT_JOURNAL_BIT : 0U))) {
        storage_error = true;
        exact = false;
        snprintf(reply, size, "ERR TRIAL FLASH\r\n");
    } else {
        short_trial = short_requested;
        trial = args[0];
        target = args[1];
        gap = args[2];
        due = HAL_GetTick() + args[3];
        finished = saved = 0U;
        exact = storage_error = pending = stop_requested = false;
        tx_error = "none";
        active = true;
        snprintf(reply, size, short_trial ? "OK TRIAL START3 version=3\r\n" : "OK TRIAL START\r\n");
    }
    return true;
}
