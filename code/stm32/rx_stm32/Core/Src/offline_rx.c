#include "offline_rx.h"
#include "main.h"
#include "rx_command_text.h"

#include <stdio.h>
#include <string.h>

/* Reserve the final 4 MiB of U24. Fixed slots make recovery and indexed reads
 * independent of the contents of a partially programmed record. */
#define LOG_BASE 0x01C00000UL
#define LOG_BYTES (4UL * 1024UL * 1024UL)
#define BLOCK_BYTES (64UL * 1024UL)
#define SLOT_BYTES 64U
#define SLOT_COUNT (LOG_BYTES / SLOT_BYTES)
#define BODY_BYTES 48U
#define QUEUE_COUNT 4U
#define FLASH_CS GPIO_PIN_12
#define FLASH_RESET GPIO_PIN_11
#define FSK_FRAME_MODE_REGISTER 0x1BU
#define PROBE_TIMEOUT_MS 5000U
#define FLASH_WIP 0x01U
#define FLASH_WEL 0x02U
#define FL_L_ERROR_MASK 0x60U

enum log_state { PROBE, SCAN, IDLE, WRITE_BODY, WRITE_COMMIT, ERASE, ERASE_WAIT, FAILED };
enum flash_model { FLASH_UNKNOWN, FLASH_S25FL256L, FLASH_W25Q256 };
static enum log_state state;
static enum flash_model model;
static uint32_t next_slot, good, lost, errors, scan_offset, erase_offset, deadline;
static uint8_t scan_data[1024];
static uint8_t queue[QUEUE_COUNT][SLOT_BYTES];
static uint8_t head, length;
static bool armed, verify_erase, short_trial;
static uint16_t highest_short_id, short_id;
static uint32_t highest_v2_id, v2_id, v2_first_slot;
static uint8_t jedec[3];
static uint8_t sr1, sr2;
static const char *failure_stage = "none";
static const char *flash_detail = "none";
static const uint8_t read_status = 0x05U, clear_status = 0x30U;
static const uint8_t read_fl_l_status2 = 0x07U, read_winbond_status2 = 0x35U;
static const uint8_t read_id = 0x9FU;

static bool spi_wait(uint32_t mask, bool set, uint32_t start)
{
    while (((SPI2->SR & mask) != 0U) != set)
        if (HAL_GetTick() - start >= 15U) return false;
    return true;
}

static bool transfer(const uint8_t *header, uint16_t header_length,
                     uint8_t *data, uint16_t size, bool read)
{
    const uint32_t start = HAL_GetTick();
    const uint32_t cr1 = SPI2->CR1;
    const uint32_t cr2 = SPI2->CR2;
    bool ok = false;
    HAL_GPIO_WritePin(GPIOB, FLASH_CS, GPIO_PIN_RESET);
    for (unsigned i = 0; i < (unsigned)header_length + size; ++i) {
        if (!spi_wait(SPI_SR_TXE, true, start)) goto end;
        *(__IO uint8_t *)&SPI2->DR =
            i < header_length ? header[i] : (read ? 0xFFU : data[i - header_length]);
        if (!spi_wait(SPI_SR_RXNE, true, start)) goto end;
        const uint8_t input = *(__IO uint8_t *)&SPI2->DR;
        if (read && i >= header_length) data[i - header_length] = input;
    }
    ok = spi_wait(SPI_SR_BSY, false, start) &&
         ((SPI2->SR & (SPI_SR_OVR | SPI_SR_MODF)) == 0U);
end:
    HAL_GPIO_WritePin(GPIOB, FLASH_CS, GPIO_PIN_SET);
    if (!ok) {
        __HAL_RCC_SPI2_FORCE_RESET();
        __HAL_RCC_SPI2_RELEASE_RESET();
        SPI2->CR2 = cr2;
        SPI2->CR1 = cr1;
        flash_detail = "spi_transfer";
    }
    return ok;
}

static bool array_command(uint8_t opcode, uint32_t offset, uint8_t *data, uint16_t size)
{
    const uint32_t address = LOG_BASE + offset;
    const uint8_t header[] = {opcode, address >> 24, address >> 16, address >> 8, address};
    return transfer(header, sizeof header, data, size, opcode == 0x13U);
}

static bool issue_write(uint8_t opcode, uint32_t offset, uint8_t *data,
                        uint16_t size, uint32_t timeout)
{
    const uint8_t wren = 0x06U;
    deadline = HAL_GetTick() + timeout;
    if (!transfer(&wren, 1U, NULL, 0U, false) ||
        !transfer(&read_status, 1U, &sr1, 1U, true)) return false;
    if ((sr1 & 3U) != 2U) {
        flash_detail = "write_enable";
        return false;
    }
    return array_command(opcode, offset, data, size);
}

/* -1: error, 0: busy, 1: complete. Only FL-L reports erase/program errors
 * in SR2 bits 6:5. W25Q256 uses read-back to verify writes and erases. */
static int complete(void)
{
    const uint8_t *read_status2 = model == FLASH_W25Q256 ?
                                  &read_winbond_status2 : &read_fl_l_status2;
    if (!transfer(&read_status, 1U, &sr1, 1U, true) ||
        !transfer(read_status2, 1U, &sr2, 1U, true)) return -1;
    if (model == FLASH_S25FL256L && (sr2 & FL_L_ERROR_MASK) != 0U) {
        if (transfer(&clear_status, 1U, NULL, 0U, false)) flash_detail = "flash_status";
        return -1;
    }
    if ((sr1 & 1U) == 0U) return 1;
    if ((int32_t)(HAL_GetTick() - deadline) < 0) return 0;
    flash_detail = "busy_timeout";
    return -1;
}

static enum flash_model identify_flash(void)
{
    if (memcmp(jedec, "\x01\x60\x19", 3U) == 0) return FLASH_S25FL256L;
    if (memcmp(jedec, "\xEF\x40\x19", 3U) == 0) return FLASH_W25Q256;
    return FLASH_UNKNOWN;
}

static void begin_probe(void)
{
    state = PROBE;
    model = FLASH_UNKNOWN;
    deadline = HAL_GetTick() + PROBE_TIMEOUT_MS;
    scan_offset = next_slot = good = 0U;
    highest_short_id = 0U;
    highest_v2_id = 0U;
    verify_erase = false;
    memset(jedec, 0, sizeof jedec);
    sr1 = sr2 = 0U;
    failure_stage = flash_detail = "none";
}

static void fail(const char *stage)
{
    failure_stage = stage;
    ++errors;
    lost += length;
    length = 0;
    armed = false;
    state = FAILED;
}

static void probe_flash(void)
{
    if (!transfer(&read_id, 1U, jedec, sizeof jedec, true) ||
        !transfer(&read_status, 1U, &sr1, 1U, true)) {
        fail("probe_bus");
        return;
    }
    model = identify_flash();
    const bool busy = (sr1 & FLASH_WIP) != 0U;
    const bool id_unavailable = jedec[0] == jedec[1] && jedec[1] == jedec[2] &&
                                (jedec[0] == 0x00U || jedec[0] == 0xFFU);
    // FL-L ignores RDID while a sticky error keeps WIP asserted. On the
    // supported board population, the FL-L SR2 response can identify that
    // condition before RDID works again. An open bus or unsupported opcode
    // cannot pass both the reserved-bit and the sticky-error tests below.
    if (model == FLASH_S25FL256L || (model == FLASH_UNKNOWN && busy && id_unavailable)) {
        if (!transfer(&read_fl_l_status2, 1U, &sr2, 1U, true)) {
            fail("probe_status");
            return;
        }
        if ((sr2 & FL_L_ERROR_MASK) != 0U &&
            (model == FLASH_S25FL256L || (sr2 & ~FL_L_ERROR_MASK) == 0U)) {
            if (!transfer(&clear_status, 1U, NULL, 0U, false) ||
                !transfer(&read_status, 1U, &sr1, 1U, true) ||
                !transfer(&read_fl_l_status2, 1U, &sr2, 1U, true) ||
                !transfer(&read_id, 1U, jedec, sizeof jedec, true)) {
                fail("probe_clear");
                return;
            }
            if ((sr1 & (FLASH_WIP | FLASH_WEL)) != 0U || sr2 != 0U ||
                identify_flash() != FLASH_S25FL256L) {
                flash_detail = "clear_status_failed";
                fail("probe_clear");
                return;
            }
            model = FLASH_S25FL256L;
            state = SCAN;
            return;
        }
        // Do not scan while an earlier operation is suspended.
        if (!busy && model == FLASH_S25FL256L && sr2 == 0U) {
            state = SCAN;
            return;
        }
    } else if (model == FLASH_W25Q256) {
        if (!transfer(&read_winbond_status2, 1U, &sr2, 1U, true)) {
            fail("probe_status");
            return;
        }
        if (!busy && (sr2 & 0x80U) == 0U) {  // W25Q256 SUS
            state = SCAN;
            return;
        }
    }
    if ((int32_t)(HAL_GetTick() - deadline) >= 0) {
        flash_detail = busy ? "busy_timeout" : "unexpected_id_or_status";
        fail("probe_status");
    }
}

static uint32_t crc32(const uint8_t *data, size_t size)
{
    uint32_t crc = UINT32_MAX;
    while (size-- != 0U) {
        crc ^= *data++;
        for (unsigned i = 0; i < 8U; ++i)
            crc = (crc >> 1) ^ ((crc & 1U) != 0U ? 0xEDB88320UL : 0U);
    }
    return ~crc;
}

static bool short_slot(const uint8_t *slot)
{
    return memcmp(slot, "OTR3", 4U) == 0;
}

static uint16_t short_payload_id(const uint8_t *payload)
{
    return (uint16_t)((payload[0] << 8U) | payload[1]);
}

static uint32_t v2_payload_id(const uint8_t *payload)
{
    return ((uint32_t)payload[0] << 24U) | ((uint32_t)payload[1] << 16U) |
           ((uint32_t)payload[2] << 8U) | payload[3];
}

static void account_trial_id(const uint8_t *slot)
{
    if (short_slot(slot)) {
        const uint16_t id = short_payload_id(slot + 16U);
        if (id > highest_short_id) highest_short_id = id;
    } else {
        const uint32_t id = v2_payload_id(slot + 16U);
        if (id > highest_v2_id) highest_v2_id = id;
    }
}

static bool valid_slot(const uint8_t *slot)
{
    uint32_t stored_crc;
    memcpy(&stored_crc, slot + BODY_BYTES, sizeof stored_crc);
    return (memcmp(slot, "OTR1", 4U) == 0 || short_slot(slot)) &&
           memcmp(slot + BODY_BYTES + 4U, "DONE", 4U) == 0 &&
           stored_crc == crc32(slot, BODY_BYTES);
}

static bool erased_slot(const uint8_t *slot)
{
    for (unsigned i = 0; i < SLOT_BYTES; ++i)
        if (slot[i] != 0xFFU) return false;
    return true;
}

void offline_rx_init(void)
{
    GPIO_InitTypeDef gpio = {0};
    __HAL_RCC_GPIOB_CLK_ENABLE();
    __HAL_RCC_SPI2_CLK_ENABLE();
    /* Keep the powered NOR out of reset while the MCU restarts. */
    HAL_GPIO_WritePin(GPIOB, FLASH_RESET | FLASH_CS, GPIO_PIN_SET);
    gpio.Pin = FLASH_RESET | FLASH_CS;
    gpio.Mode = GPIO_MODE_OUTPUT_PP;
    gpio.Speed = GPIO_SPEED_FREQ_HIGH;
    HAL_GPIO_Init(GPIOB, &gpio);
    gpio.Pin = GPIO_PIN_13 | GPIO_PIN_15;
    gpio.Mode = GPIO_MODE_AF_PP;
    gpio.Alternate = GPIO_AF5_SPI2;
    HAL_GPIO_Init(GPIOB, &gpio);
    /* Ignored SPI opcodes can leave MISO undriven during the probe. */
    gpio.Pin = GPIO_PIN_14;
    gpio.Pull = GPIO_PULLUP;
    HAL_GPIO_Init(GPIOB, &gpio);

    __HAL_RCC_SPI2_FORCE_RESET();
    __HAL_RCC_SPI2_RELEASE_RESET();
    SPI2->CR2 = (7U << SPI_CR2_DS_Pos) | SPI_CR2_FRXTH;
    SPI2->CR1 = SPI_CR1_MSTR | SPI_CR1_SSM | SPI_CR1_SSI | (4U << SPI_CR1_BR_Pos);
    SPI2->CR1 |= SPI_CR1_SPE;
    begin_probe();
}

void offline_rx_frame(const fpga_rx_spi_frame_meta_t *meta, const uint8_t *payload)
{
    if (!armed || meta->frame_type != 0U) return;
    if (short_trial) {
        if (meta->version != 3U || meta->payload_length != 4U ||
            short_payload_id(payload) != short_id) return;
    } else if (meta->version != 2U || meta->payload_length != 32U ||
               v2_payload_id(payload) != v2_id) return;
    if ((length == QUEUE_COUNT) || (next_slot + length >= SLOT_COUNT)) {
        ++lost;
        return;
    }
    uint8_t *slot = queue[(head + length) % QUEUE_COUNT];
    memset(slot, 0xFF, SLOT_BYTES);
    memcpy(slot, short_trial ? "OTR3" : "OTR1", 4U);
    slot[4] = !short_trial && meta->timestamp_valid;
    slot[5] = meta->sequence;
    const uint64_t timestamp = short_trial ? 0U : meta->timestamp_ms;
    memcpy(slot + 8, &timestamp, sizeof(timestamp));
    memcpy(slot + 16, payload, meta->payload_length);
    const uint32_t crc = crc32(slot, BODY_BYTES);
    memcpy(slot + BODY_BYTES, &crc, sizeof crc);
    memcpy(slot + BODY_BYTES + 4U, "DONE", 4U);
    ++length;
}

void offline_rx_service(void)
{
    int status;
    switch (state) {
    case PROBE:
        probe_flash();
        break;
    case SCAN:
        if (!array_command(0x13U, scan_offset, scan_data, sizeof scan_data)) {
            fail("scan");
            break;
        }
        for (unsigned i = 0; i < sizeof scan_data; i += SLOT_BYTES) {
            if (!erased_slot(&scan_data[i])) {
                next_slot = (scan_offset + i) / SLOT_BYTES + 1U;
                if (valid_slot(&scan_data[i])) {
                    ++good;
                    account_trial_id(&scan_data[i]);
                }
            }
        }
        scan_offset += sizeof scan_data;
        if (scan_offset == LOG_BYTES) {
            if (verify_erase && next_slot != 0U) {
                flash_detail = "not_blank";
                fail("erase_verify");
            } else {
                state = IDLE;
            }
            verify_erase = false;
        }
        break;
    case IDLE:
        if (length == 0U) return;
        if (issue_write(0x12U, next_slot * SLOT_BYTES, queue[head], BODY_BYTES, 100U))
            state = WRITE_BODY;
        else fail("write_body_start");
        break;
    case WRITE_BODY:
        status = complete();
        if (status == 0) return;
        if (status < 0) fail("write_body");
        else if (issue_write(0x12U, next_slot * SLOT_BYTES + BODY_BYTES,
                             queue[head] + BODY_BYTES, SLOT_BYTES - BODY_BYTES, 100U))
            state = WRITE_COMMIT;
        else fail("commit_start");
        break;
    case WRITE_COMMIT: {
        uint8_t stored[SLOT_BYTES];
        status = complete();
        if (status == 0) return;
        if (status < 0) {
            fail("commit");
            break;
        }
        if (!array_command(0x13U, next_slot * SLOT_BYTES, stored, sizeof stored)) {
            fail("verify");
            break;
        }
        if (memcmp(stored, queue[head], sizeof stored) != 0) {
            flash_detail = "readback_mismatch";
            fail("verify");
            break;
        }
        account_trial_id(stored);
        ++next_slot;
        ++good;
        --length;
        head = (head + 1U) % QUEUE_COUNT;
        state = IDLE;
        break;
    }
    case ERASE:
        if (erase_offset == 0U) {
            next_slot = 0U;
            good = 0U;
            lost = 0U;
            errors = 0U;
            scan_offset = 0U;
            highest_short_id = 0U;
            highest_v2_id = v2_id = v2_first_slot = 0U;
            verify_erase = true;
            state = SCAN;
            break;
        }
        erase_offset -= BLOCK_BYTES;
        if (issue_write(0xDCU, erase_offset, NULL, 0U, 5000U)) state = ERASE_WAIT;
        else fail("erase_start");
        break;
    case ERASE_WAIT:
        status = complete();
        if (status < 0) fail("erase");
        if (status > 0) state = ERASE;
        break;
    case FAILED:
        break;
    }
}

static bool select_frame_mode(fpga_rx_spi_t *fpga, uint8_t version)
{
    uint8_t mode, firmware;
    if (fpga_rx_spi_probe(fpga, &firmware) != FPGA_RX_SPI_OK || firmware == 0xFFU ||
        fpga_rx_spi_read_registers(fpga, FSK_FRAME_MODE_REGISTER, &mode, 1U) != FPGA_RX_SPI_OK)
        return false;
    if (mode == 0U) return version == 2U; /* Identified legacy FPGA. */
    if (mode == version) return true;
    if (fpga_rx_spi_write_registers(fpga, FSK_FRAME_MODE_REGISTER, &version, 1U) != FPGA_RX_SPI_OK)
        return false;

    const uint32_t started = HAL_GetTick();
    do {
        if (fpga_rx_spi_read_registers(fpga, FSK_FRAME_MODE_REGISTER, &mode, 1U) != FPGA_RX_SPI_OK)
            break;
        if ((mode & 0x80U) == 0U) return mode == version;
        HAL_Delay(1U);
    } while (HAL_GetTick() - started < 500U);

    const uint8_t cancel = 0U;
    return fpga_rx_spi_write_registers(fpga, FSK_FRAME_MODE_REGISTER, &cancel, 1U) == FPGA_RX_SPI_OK &&
           fpga_rx_spi_read_registers(fpga, FSK_FRAME_MODE_REGISTER, &mode, 1U) == FPGA_RX_SPI_OK &&
           mode == version;
}

bool offline_rx_command(fpga_rx_spi_t *fpga, const char *line, char *reply, size_t size)
{
    if (strncmp(line, "LOG ", 4U) != 0) return false;
    if (strcmp(line, "LOG STATUS") == 0) {
        const char *mode = "ready";
        if (state == PROBE || state == SCAN) mode = "scan";
        if (state == FAILED) mode = "error";
        if (state == ERASE || state == ERASE_WAIT) mode = "erase";
        snprintf(reply, size, "OK LOG STATUS mode=%s armed=%u next=%lu saved=%lu pending=%u lost=%lu errors=%lu capacity=%lu id=%02X%02X%02X stage=%s detail=%s sr1=%02X sr2=%02X short_max=%u v2_max=%lu v2_trial=%lu v2_first=%lu\r\n",
                 mode, armed, (unsigned long)next_slot, (unsigned long)good, length,
                 (unsigned long)lost, (unsigned long)errors, SLOT_COUNT,
                 jedec[0], jedec[1], jedec[2], failure_stage, flash_detail, sr1, sr2,
                 (unsigned)highest_short_id, (unsigned long)highest_v2_id,
                 (unsigned long)v2_id, (unsigned long)v2_first_slot);
        return true;
    }
    if (strcmp(line, "LOG STOP") == 0) {
        armed = false;
        if (short_trial && !select_frame_mode(fpga, 2U)) {
            snprintf(reply, size, "ERR LOG FRAME_MODE\r\n");
            return true;
        }
        short_trial = false;
        snprintf(reply, size, "OK LOG STOP\r\n");
        return true;
    }
    if (strcmp(line, "LOG RECOVER") == 0) {
        if (state == FAILED) {
            begin_probe();
            snprintf(reply, size, "OK LOG RECOVER\r\n");
        } else {
            snprintf(reply, size, "ERR LOG %s\r\n", state == IDLE ? "NOT_FAILED" : "BUSY");
        }
        return true;
    }
    if (state != IDLE || length != 0U) {
        snprintf(reply, size, "ERR LOG %s\r\n", state == FAILED ? "FLASH" : "BUSY");
        return true;
    }
    uint32_t requested_id;
    const bool start_short = strncmp(line, "LOG START3 ", 11U) == 0;
    const bool start_v2 = strncmp(line, "LOG START ", 10U) == 0;
    if (strcmp(line, "LOG START") == 0) {
        snprintf(reply, size, "ERR LOG V2_ID_REQUIRED\r\n");
        return true;
    }
    if (start_short || start_v2) {
        if (!rx_command_parse_u32_fields(line + (start_short ? 11U : 10U), &requested_id, 1U))
            snprintf(reply, size, "ERR LOG ARGUMENT\r\n");
        else if (armed) snprintf(reply, size, "ERR LOG STOP_FIRST\r\n");
        else if (next_slot >= SLOT_COUNT) snprintf(reply, size, "ERR LOG FULL\r\n");
        else if (start_short && (requested_id <= highest_short_id || requested_id > UINT16_MAX))
            snprintf(reply, size, "ERR LOG SHORT_ID\r\n");
        else if (start_v2 && requested_id <= highest_v2_id)
            snprintf(reply, size, "ERR LOG V2_ID\r\n");
        else if (start_short && !select_frame_mode(fpga, 3U))
            snprintf(reply, size, "ERR LOG FRAME_MODE\r\n");
        else if (!start_short && !select_frame_mode(fpga, 2U))
            snprintf(reply, size, "ERR LOG FRAME_MODE\r\n");
        else {
            short_trial = start_short;
            if (start_short) {
                short_id = (uint16_t)requested_id;
            } else {
                v2_id = requested_id;
                v2_first_slot = next_slot;
            }
            armed = true;
            snprintf(reply, size, start_short ? "OK LOG START3 mode=3\r\n" : "OK LOG START\r\n");
        }
        return true;
    }
    if (armed) {
        snprintf(reply, size, "ERR LOG STOP_FIRST\r\n");
        return true;
    }
    if (strcmp(line, "LOG ERASE CONFIRM") == 0) {
        erase_offset = (next_slot * SLOT_BYTES + BLOCK_BYTES - 1U) / BLOCK_BYTES * BLOCK_BYTES;
        state = ERASE;
        snprintf(reply, size, "OK LOG ERASE\r\n");
        return true;
    }
    uint32_t fields[2];
    if (strncmp(line, "LOG READ ", 9U) == 0 &&
        rx_command_parse_u32_fields(line + 9U, fields, 2U) &&
        fields[1] >= 1U && fields[1] <= 3U &&
        fields[0] < next_slot && fields[1] <= next_slot - fields[0]) {
        const uint32_t slot = fields[0], count = fields[1];
        int written = snprintf(reply, size, "OK LOG READ %lu", (unsigned long)slot);
        if (written < 0 || (size_t)written >= size) goto response_overflow;
        size_t used = (size_t)written;
        uint8_t data[SLOT_BYTES];
        for (unsigned long j = 0; j < count; ++j) {
            if (!array_command(0x13U, (slot + j) * SLOT_BYTES, data, sizeof data)) {
                fail("read");
                snprintf(reply, size, "ERR LOG FLASH\r\n");
                return true;
            }
            if (!valid_slot(data)) {
                written = snprintf(reply + used, size - used, " -");
            } else {
                char hex[65];
                static const char digits[] = "0123456789ABCDEF";
                uint64_t stamp;
                memcpy(&stamp, data + 8U, sizeof stamp);
                const unsigned bytes = short_slot(data) ? 4U : 32U;
                for (unsigned i = 0; i < bytes; ++i) {
                    hex[2U * i] = digits[data[16U + i] >> 4U];
                    hex[2U * i + 1U] = digits[data[16U + i] & 15U];
                }
                hex[2U * bytes] = '\0';
                written = snprintf(reply + used, size - used, " %u,%lu%09lu,%s",
                                   data[4], (unsigned long)(stamp / 1000000000U),
                                   (unsigned long)(stamp % 1000000000U), hex);
            }
            if (written < 0 || (size_t)written >= size - used) goto response_overflow;
            used += (size_t)written;
        }
        if (size - used < 3U) goto response_overflow;
        memcpy(reply + used, "\r\n", 3U);
    } else snprintf(reply, size, "ERR LOG COMMAND_OR_RANGE\r\n");
    return true;

response_overflow:
    snprintf(reply, size, "ERR LOG BUFFER\r\n");
    return true;
}
