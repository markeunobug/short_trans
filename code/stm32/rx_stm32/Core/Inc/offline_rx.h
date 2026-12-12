#ifndef OFFLINE_RX_H
#define OFFLINE_RX_H

#include "fpga_rx_spi.h"

void offline_rx_init(void);
void offline_rx_service(void);
void offline_rx_frame(const fpga_rx_spi_frame_meta_t *meta, const uint8_t *payload);
bool offline_rx_command(fpga_rx_spi_t *fpga, const char *line, char *reply, size_t size);

#endif
