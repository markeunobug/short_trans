"""Exercise production flash recovery and RX UART command framing on the host."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile

PROJECT = Path(__file__).resolve().parents[1]

FLASH_MOCK = r'''
#include <assert.h>

static uint8_t nor[LOG_BYTES];
static uint8_t status1, status2;
static uint32_t tick;
static unsigned clears;
static bool ignore_clear, winbond, has_flash = true;
static uint32_t HAL_GetTick(void) { return tick; }

typedef struct { uint32_t Pin, Mode, Speed, Alternate, Pull; } GPIO_InitTypeDef;
static struct { uint32_t CR1, CR2; } spi;
#define SPI2 (&spi)
#define GPIOB 0
#define GPIO_PIN_11 (1U << 11)
#define GPIO_PIN_12 (1U << 12)
#define GPIO_PIN_13 (1U << 13)
#define GPIO_PIN_14 (1U << 14)
#define GPIO_PIN_15 (1U << 15)
#define GPIO_MODE_OUTPUT_PP 1
#define GPIO_MODE_AF_PP 2
#define GPIO_SPEED_FREQ_HIGH 3
#define GPIO_PULLUP 1
#define GPIO_AF5_SPI2 5
#define GPIO_PIN_SET 1
#define SPI_CR2_DS_Pos 8
#define SPI_CR2_FRXTH (1U << 12)
#define SPI_CR1_MSTR (1U << 2)
#define SPI_CR1_SSM (1U << 9)
#define SPI_CR1_SSI (1U << 8)
#define SPI_CR1_BR_Pos 3
#define SPI_CR1_SPE (1U << 6)
#define __HAL_RCC_GPIOB_CLK_ENABLE() ((void)0)
#define __HAL_RCC_SPI2_CLK_ENABLE() ((void)0)
#define __HAL_RCC_SPI2_FORCE_RESET() ((void)0)
#define __HAL_RCC_SPI2_RELEASE_RESET() ((void)0)
static void HAL_GPIO_Init(int port, const GPIO_InitTypeDef *gpio)
{
    (void)port;
    if (gpio->Pin & GPIO_PIN_14) assert(gpio->Pull == GPIO_PULLUP);
}
static void HAL_GPIO_WritePin(int port, uint32_t pins, int state)
{
    (void)port;
    assert(!(pins & FLASH_RESET) || state == GPIO_PIN_SET);
}

static bool transfer(const uint8_t *header, uint16_t header_length,
                     uint8_t *data, uint16_t size, bool read)
{
    switch (*header) {
    case 0x9F:
        assert(read && size == 3);
        if (!has_flash || (status1 & FLASH_WIP)) memset(data, 0xFF, size);
        else memcpy(data, winbond ? "\xEF\x40\x19" : "\x01\x60\x19", size);
        return true;
    case 0x05:
        *data = has_flash ? status1 : 0xFF;
        return true;
    case 0x07:
        *data = has_flash && !winbond ? status2 : 0xFF;
        return true;
    case 0x35:
        assert(winbond);
        *data = status2;
        return true;
    case 0x30:
        assert(has_flash && !winbond && !read && (status2 & FL_L_ERROR_MASK));
        ++clears;
        if (!ignore_clear) status1 = status2 = 0;
        return true;
    case 0x13: {
        assert(read && header_length == 5 && !(status1 & FLASH_WIP));
        const uint32_t address = ((uint32_t)header[1] << 24) |
            ((uint32_t)header[2] << 16) | ((uint32_t)header[3] << 8) | header[4];
        assert(address >= LOG_BASE && address + size <= LOG_BASE + LOG_BYTES);
        memcpy(data, nor + address - LOG_BASE, size);
        return true;
    }
    default:
        assert(!"unexpected write, erase or Flash reset during recovery");
        return false;
    }
}
'''

FLASH_CHECKS = r'''
static char response[512];
static const char *command(const char *line)
{
    assert(offline_rx_command(NULL, line, response, sizeof response));
    return response;
}

static void check_log(const uint8_t *committed, const char *previous_read)
{
    while (state == SCAN) offline_rx_service();
    assert(state == IDLE);
    assert(memcmp(nor, committed, SLOT_BYTES) == 0);
    assert(strstr(command("LOG STATUS"), "mode=ready"));
    assert(strstr(response, "next=2 saved=1"));
    assert(strstr(response, "v2_max=42"));
    assert(strcmp(command("LOG READ 0 2"), previous_read) == 0);
}

int main(void)
{
    uint8_t committed[SLOT_BYTES];
    memset(nor, 0xFF, sizeof nor);
    armed = true;
    v2_id = 42;
    fpga_rx_spi_frame_meta_t metadata = {.version=2, .payload_length=32};
    const uint8_t payload[32] = {0, 0, 0, 42, 0xA5};
    offline_rx_frame(&metadata, payload);
    assert(length == 1);
    memcpy(committed, queue[head], SLOT_BYTES);
    memcpy(nor, committed, SLOT_BYTES);
    memcpy(nor + SLOT_BYTES, committed, BODY_BYTES); /* interrupted append */
    armed = false;
    length = 0;
    offline_rx_init();
    offline_rx_service();
    while (state == SCAN) offline_rx_service();
    char previous_read[sizeof response];
    strcpy(previous_read, command("LOG READ 0 2"));
    assert(strstr(previous_read, "0000002AA5") && strstr(previous_read, " -\r\n"));

    /* MCU state restarts while the powered NOR retains its log and status. */
    for (status2 = 0x20U; status2 != 0U;) {
        status1 = FLASH_WIP | FLASH_WEL;
        const uint8_t fault = status2;
        offline_rx_init();
        offline_rx_service();
        check_log(committed, previous_read);
        status2 = fault == 0x20U ? 0x40U : 0U;
    }
    assert(clears == 2);

    status1 = FLASH_WIP;
    begin_probe();
    offline_rx_service();
    assert(state == PROBE && clears == 2);
    status1 = 0;
    offline_rx_service();
    check_log(committed, previous_read);

    status1 = FLASH_WIP;
    status2 = FL_L_ERROR_MASK;
    ignore_clear = true;
    begin_probe();
    offline_rx_service();
    assert(state == FAILED && clears == 3);
    assert(strstr(command("LOG STATUS"), "stage=probe_clear detail=clear_status_failed"));
    ignore_clear = false;
    assert(strcmp(command("LOG RECOVER"), "OK LOG RECOVER\r\n") == 0);
    assert(strcmp(command("LOG RECOVER"), "ERR LOG BUSY\r\n") == 0);
    offline_rx_service();
    check_log(committed, previous_read);
    assert(clears == 4);

    winbond = true;
    status1 = FLASH_WIP;
    status2 = 0x60U; /* Winbond SR2 bits 6:5 are not error flags. */
    begin_probe();
    offline_rx_service();
    assert(state == PROBE && clears == 4);
    status1 = 0;
    offline_rx_service();
    check_log(committed, previous_read);

    has_flash = false; /* Open bus must time out without any clear command. */
    begin_probe();
    offline_rx_service();
    assert(state == PROBE && clears == 4);
    tick += PROBE_TIMEOUT_MS;
    offline_rx_service();
    assert(state == FAILED && clears == 4);
    puts("PASS RX NOR busy, sticky P_ERR/E_ERR, soft reboot, LOG RECOVER, retained logs and Winbond");
    return 0;
}
'''

UART_MOCK = r'''
#include "rs485_command_timing.h"
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#define USART_ISR_BUSY 1U
#define USART_ISR_RXNE_RXFNE 2U
typedef struct { uint32_t ISR; } uart_registers_t;
static uart_registers_t uart_registers;
static struct {
    struct { uint32_t BaudRate; } Init;
    uart_registers_t *Instance;
} huart1 = {.Instance = &uart_registers};
static char rs485a_line[16], reply[32];
static uint8_t rs485a_line_length, rs485a_line_overflow, rs485a_erase_count;
static uint8_t rs485a_rx_head, rs485a_rx_tail;
static uint32_t rs485a_last_input_ms, tick, sent;
static bool rs485a_rx_corrupt;
static uint32_t HAL_GetTick(void) { return tick; }
static void HAL_Delay(uint32_t ms) { tick += ms; }
static void Rs485A_SendText(const char *text) { ++sent; strcpy(reply, text); }
static void Rs485A_HandleLine(const char *line) { assert(!strcmp(line, "HELLO")); Rs485A_SendText("OK"); }
'''

UART_CHECKS = r'''
int main(void)
{
    const uint32_t baud[] = {9600, 19200, 115200};
    const uint32_t delay[] = {6, 4, 1};
    for (unsigned i = 0; i < 3; ++i) {
        huart1.Init.BaudRate = baud[i];
        const char *lines[] = {"HELLO\r", "HELLO\n", "HELLO\r\n",
                               "XXXXXXXXXXXXXXXXXXXX\r\n", "\1\r\n"};
        const char *responses[] = {"OK", "OK", "OK", "ERR LINE TOO LONG\r\n", "ERR UART RX\r\n"};
        for (unsigned j = 0; j < 5; ++j) {
            const uint32_t before = sent, start = tick;
            for (const char *p = lines[j]; *p; ++p) Rs485A_ProcessByte(*p == 1 ? 0 : (uint8_t)*p);
            assert(sent == before + 1 && tick - start == delay[i]);
            assert(strcmp(reply, responses[j]) == 0);
        }
        assert(Rs485A_Receiving()); /* Last LF was just drained from the ring. */
        tick += delay[i];
        assert(!Rs485A_Receiving());
        uart_registers.ISR = USART_ISR_BUSY;
        assert(Rs485A_Receiving());
        uart_registers.ISR = 0;
        Rs485A_ProcessByte('H');
        tick += delay[i];
        assert(Rs485A_Receiving());
        Rs485A_DiscardLine();
    }
    puts("PASS RX RS485 CR, LF, CRLF and normal/error reply guards at 9600/19200/115200");
}
'''

ECC_MOCK = r'''
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <assert.h>
#define FLASH_BASE 0x08000000U
#define FLASH_PAGE_SIZE 2048U
#define FLASH_FLAG_ECCC FLASH_ECCR_ECCC
#define FLASH_FLAG_ECCD FLASH_ECCR_ECCD
#define ECC_FLAGS (FLASH_FLAG_ECCD | FLASH_FLAG_ECCC)
static struct { uint32_t ECCR; } flash;
#define FLASH (&flash)
#define __HAL_FLASH_GET_FLAG(flag) (flash.ECCR & (flag))
#define __HAL_FLASH_CLEAR_FLAG(flag) (flash.ECCR &= ~(flag))
#define __DSB() ((void)0)
#define __ISB() ((void)0)
static volatile bool reading_journal, journal_ecc;

bool offline_tx_journal_ecc(void);
static bool inject_eccd, nmi_handled;
static unsigned journal_reads;
static const uint32_t word = 0x12345678U;

static uint32_t mock_flash_read(uint32_t address)
{
    assert(reading_journal);
    assert(address >= JOURNAL_ADDRESS && address < JOURNAL_ADDRESS + FLASH_PAGE_SIZE);
    ++journal_reads;
    if (inject_eccd && (address & 4U) == 0U) {
        /* Inject a detection on the read. A pending ECC flag freezes
         * ADDR_ECC, so the handler would still see the prior address. */
        if ((flash.ECCR & ECC_FLAGS) == 0U)
            flash.ECCR = address - FLASH_BASE;
        flash.ECCR |= FLASH_FLAG_ECCD;
        nmi_handled = offline_tx_journal_ecc();
    }
    return (address & 4U) == 0U ? word : ~word;
}
'''

ECC_CHECKS = r'''
int main(void)
{
    const uint32_t start = JOURNAL_ADDRESS - FLASH_BASE;
    const uint32_t journal_words[] = {start, start + FLASH_PAGE_SIZE - 8U};
    flash.ECCR = FLASH_FLAG_ECCD | start;
    assert(!offline_tx_journal_ecc() && __HAL_FLASH_GET_FLAG(FLASH_FLAG_ECCD));
    reading_journal = true;
    flash.ECCR = start;
    assert(!offline_tx_journal_ecc() && !journal_ecc);
    const uint32_t other[] = {0, start - 8U, start + FLASH_PAGE_SIZE,
                              start | FLASH_ECCR_SYSF_ECC};
    for (unsigned i = 0; i < sizeof other / sizeof *other; ++i) {
        flash.ECCR = ECC_FLAGS | other[i];
        assert(!offline_tx_journal_ecc() && !journal_ecc);
        assert((flash.ECCR & ECC_FLAGS) == ECC_FLAGS);
    }
    for (unsigned i = 0; i < sizeof journal_words / sizeof *journal_words; ++i) {
        flash.ECCR = ECC_FLAGS | journal_words[i];
        journal_ecc = false;
        assert(offline_tx_journal_ecc() && journal_ecc);
        assert((flash.ECCR & ECC_FLAGS) == 0U);
    }
    puts("PASS TX accepts ECCD for the journal page only while reading the journal");

    uint32_t value;
    reading_journal = false;
    flash.ECCR = FLASH_FLAG_ECCC | (start - 8U);
    inject_eccd = true;
    assert(!read_word(0U, &value));
    assert(nmi_handled && journal_ecc && !reading_journal);
    assert(journal_reads == 2 && (flash.ECCR & ECC_FLAGS) == 0U);
    assert((flash.ECCR & FLASH_ECCR_ADDR_ECC) == start);

    flash.ECCR = FLASH_FLAG_ECCC | (start - 8U);
    inject_eccd = false;
    assert(read_word(1U, &value) && value == word);
    assert(!journal_ecc && !reading_journal);
    assert(journal_reads == 4 && (flash.ECCR & ECC_FLAGS) == 0U);
    puts("PASS TX clears stale code-page ECCC before reading and handles a new journal ECCD");
}
'''


def function(source, name):
    start = re.search(r"^[^\n;]+\b" + name + r"\([^;]*?\)\n\{", source, re.M).start()
    return source[start:source.index("\n}", start) + 2]


def run_mock(build, name, source, *extra):
    harness = build / f"{name}.c"
    harness.write_text(source)
    exe = build / f"{name}.exe"
    subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-ffunction-sections", "-Wl,--gc-sections",
                    "-I" + str(PROJECT.parent), "-I" + str(PROJECT / "Core/Inc"),
                    str(harness), *map(str, extra), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    core = PROJECT / "Core/Src"
    flash = (core / "offline_rx.c").read_text().replace('#include "main.h"\n', "")
    flash = (flash[:flash.index("static bool spi_wait")] + FLASH_MOCK +
             flash[flash.index("static bool array_command"):])
    flash = flash.replace(function(flash, "select_frame_mode"), """
static bool select_frame_mode(fpga_rx_spi_t *fpga, uint8_t version)
{ (void)fpga; (void)version; return true; }
""")
    uart = (core / "main.c").read_text()
    tx = PROJECT.parent / "tx_stm32"
    cmsis = (tx / "Drivers/CMSIS/Device/ST/STM32G4xx/Include/stm32g431xx.h").read_text()
    ecc_defines = re.findall(r"^#define FLASH_ECCR_(?:ADDR_ECC|SYSF_ECC|ECCC|ECCD)"
                             r"(?:_Pos|_Msk)?\b[^\n]*",
                             cmsis, re.M)
    assert len(ecc_defines) == 12
    tx_flash = (tx / "Core/Src/offline_tx.c").read_text()
    journal_address = re.search(r"^#define JOURNAL_ADDRESS.*", tx_flash, re.M).group()
    journal_read = function(tx_flash, "read_word")
    journal_read, address_count = re.subn(
        r"const volatile uint32_t \*address = \(const volatile uint32_t \*\)([^;]*);",
        r"const uint32_t address = \1;", journal_read)
    journal_read, read_count = re.subn(r"address\[([01])\]",
                                      r"mock_flash_read(address + 4U * \1)", journal_read)
    assert address_count == 1 and read_count == 2
    with tempfile.TemporaryDirectory(dir=args.output) as tmp:
        build = Path(tmp)
        run_mock(build, "offline_rx", flash + FLASH_CHECKS,
                 core / "rx_command_text.c")
        run_mock(build, "rs485_rx", UART_MOCK + function(uart, "Rs485A_DiscardLine") +
                 "\n" + function(uart, "Rs485A_Receiving") +
                 "\n" + function(uart, "Rs485A_ProcessByte") + UART_CHECKS)
        run_mock(build, "journal_ecc", "\n".join(ecc_defines) + "\n" + journal_address +
                 ECC_MOCK + function(tx_flash, "offline_tx_journal_ecc") +
                 "\n" + journal_read + ECC_CHECKS)


if __name__ == "__main__":
    main()
