# SPDX-License-Identifier: GPL-3.0-or-later
CC = arm-none-eabi-gcc
CFLAGS = -mcpu=cortex-a9 -marm -mfloat-abi=soft -O2 -ffreestanding -nostdlib -Wall
all: pltest.elf pfbtest.elf
%.elf: start.S %.c common.h link.ld
	$(CC) $(CFLAGS) -T link.ld -o $@ start.S $*.c -lgcc
clean:
	rm -f pltest.elf pfbtest.elf
