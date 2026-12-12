#ifndef OFFLINE_TX_H
#define OFFLINE_TX_H

#include <stdbool.h>
#include <stddef.h>

void offline_tx_init(void);
void offline_tx_service(void);
bool offline_tx_command(const char *line, char *reply, size_t size);
bool offline_tx_journal_ecc(void);

#endif
