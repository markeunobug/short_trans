#ifndef RS485_COMMAND_TIMING_H
#define RS485_COMMAND_TIMING_H

#include <stdint.h>

#define RS485_DEFAULT_BAUD 115200U
#define RS485_CHAR_BITS 10U   /* 8N1 */
#define RS485_GUARD_CHARS 3U
#define RS485_CRLF_TAIL_CHARS 1U
#define RS485_ADAPTER_MARGIN_MS 1U
#define RS485_DEFAULT_GUARD_MS 1U

static inline uint32_t rs485_reply_guard_ms(uint32_t baud)
{
    if (baud == 0U || baud >= RS485_DEFAULT_BAUD) return RS485_DEFAULT_GUARD_MS;
    /* A trailing LF can still be on the wire when the parser sees CR. */
    const uint32_t bit_ms = (RS485_GUARD_CHARS + RS485_CRLF_TAIL_CHARS) *
                            RS485_CHAR_BITS * 1000U;
    return (bit_ms + baud - 1U) / baud + RS485_ADAPTER_MARGIN_MS;
}

#endif
