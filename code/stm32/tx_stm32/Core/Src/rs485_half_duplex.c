#include "rs485_half_duplex.h"

#include <stdio.h>
#include <string.h>

HAL_StatusTypeDef rs485_half_duplex_init(rs485_half_duplex_t *bus,
                                         UART_HandleTypeDef *uart,
                                         GPIO_TypeDef *enable_port,
                                         uint16_t enable_pin)
{
    if ((bus == NULL) || (uart == NULL) ||
        (enable_port == NULL) || (enable_pin == 0U))
    {
        return HAL_ERROR;
    }

    bus->uart = uart;
    bus->enable_port = enable_port;
    bus->enable_pin = enable_pin;
    rs485_half_duplex_set_receive(bus);
    return HAL_OK;
}

void rs485_half_duplex_set_receive(rs485_half_duplex_t *bus)
{
    if ((bus != NULL) && (bus->enable_port != NULL))
    {
        HAL_GPIO_WritePin(bus->enable_port, bus->enable_pin, GPIO_PIN_RESET);
    }
}

HAL_StatusTypeDef rs485_half_duplex_transmit(rs485_half_duplex_t *bus,
                                             const uint8_t *data,
                                             uint16_t length,
                                             uint32_t timeout_ms)
{
    HAL_StatusTypeDef result;

    if ((bus == NULL) || (bus->uart == NULL) ||
        (bus->enable_port == NULL) || (data == NULL) || (length == 0U))
    {
        return HAL_ERROR;
    }

    // 8N1 on USART1. Keep the existing margin in addition to wire time.
    const uint32_t baud = bus->uart->Init.BaudRate;
    if (timeout_ms != HAL_MAX_DELAY && baud != 0U)
    {
        const uint32_t wire_ms = ((uint32_t)length * 10000U + baud - 1U) / baud;
        timeout_ms += wire_ms;
    }
    HAL_GPIO_WritePin(bus->enable_port, bus->enable_pin, GPIO_PIN_SET);
    result = HAL_UART_Transmit(bus->uart, data, length, timeout_ms);
    HAL_GPIO_WritePin(bus->enable_port, bus->enable_pin, GPIO_PIN_RESET);
    return result;
}

static HAL_StatusTypeDef apply_baud(UART_HandleTypeDef *uart, uint32_t baud,
                                    uint8_t *irq_byte)
{
    if (HAL_UART_AbortReceive(uart) != HAL_OK)
    {
        return HAL_ERROR;
    }
    uart->Init.BaudRate = baud;
    if (HAL_UART_Init(uart) != HAL_OK)
    {
        return HAL_ERROR;
    }
    __HAL_UART_SEND_REQ(uart, UART_RXDATA_FLUSH_REQUEST);
    __HAL_UART_CLEAR_FLAG(uart, UART_CLEAR_OREF | UART_CLEAR_NEF |
                                 UART_CLEAR_FEF | UART_CLEAR_PEF);
    HAL_NVIC_ClearPendingIRQ(USART1_IRQn);
    return HAL_UART_Receive_IT(uart, irq_byte, 1U);
}

bool rs485_half_duplex_handle_baud(rs485_half_duplex_t *bus, const char *line,
                                    uint8_t *irq_byte, bool allow_change,
                                    void (*discard_rx)(void))
{
    static const struct { const char *text; uint32_t baud; } rates[] = {
        {"9600", 9600U}, {"19200", 19200U}, {"38400", 38400U},
        {"57600", 57600U}, {"115200", 115200U}
    };
    uint32_t next_baud = 0U;
    const uint32_t current_baud = bus->uart->Init.BaudRate;
    const char *reply;
    char response[32];

    if (strcmp(line, "BAUD GET") == 0)
    {
        snprintf(response, sizeof response, "OK BAUD %lu\r\n", (unsigned long)current_baud);
        reply = response;
    }
    else if (strncmp(line, "BAUD SET ", 9U) == 0)
    {
        for (size_t i = 0; i < sizeof rates / sizeof rates[0]; ++i)
        {
            if (strcmp(line + 9, rates[i].text) == 0)
            {
                next_baud = rates[i].baud;
                break;
            }
        }
        if (next_baud == 0U)
        {
            reply = "ERR BAUD RATE\r\n";
        }
        else if (!allow_change)
        {
            next_baud = 0U;
            reply = "ERR BAUD BUSY\r\n";
        }
        else
        {
            snprintf(response, sizeof response, "OK BAUD SET %lu\r\n", (unsigned long)next_baud);
            reply = response;
        }
    }
    else
    {
        return false;
    }

    // HAL_UART_Transmit waits for TC. The acknowledgement leaves at the old baud.
    if (rs485_half_duplex_transmit(bus, (const uint8_t *)reply,
                                  (uint16_t)strlen(reply), 100U) == HAL_OK &&
        next_baud != 0U && next_baud != current_baud)
    {
        // Do not let the receive ISR run while HAL tears down and rearms RX.
        // Keep SysTick and the other peripherals running during HAL_Init.
        const uint32_t irq_enabled = NVIC_GetEnableIRQ(USART1_IRQn);
        HAL_NVIC_DisableIRQ(USART1_IRQn);
        discard_rx();
        if (apply_baud(bus->uart, next_baud, irq_byte) != HAL_OK)
        {
            (void)apply_baud(bus->uart, current_baud, irq_byte);
        }
        if (irq_enabled != 0U)
        {
            HAL_NVIC_EnableIRQ(USART1_IRQn);
        }
    }
    return true;
}

HAL_StatusTypeDef rs485_half_duplex_receive(rs485_half_duplex_t *bus,
                                            uint8_t *data,
                                            uint16_t length,
                                            uint32_t timeout_ms)
{
    if ((bus == NULL) || (bus->uart == NULL) ||
        (bus->enable_port == NULL) || (data == NULL) || (length == 0U))
    {
        return HAL_ERROR;
    }

    rs485_half_duplex_set_receive(bus);
    return HAL_UART_Receive(bus->uart, data, length, timeout_ms);
}
