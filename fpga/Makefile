# SPDX-License-Identifier: GPL-3.0-or-later
# Web-888 open FPGA
#   make tables      regenerate ROM tables (rtl/gen)
#   make sim         run all simulations (Icarus Verilog) + analysis; they
#                    are independent: make -j$(nproc) -O sim
#   make hf / vhf    build bitstreams with Vivado (PATH or local.mk)
#   make ci          build both on the project's CI runner (scripts/ci-build.sh)
#   make pfb         the channelizer bitstream (web888_core PFB = 1)
#   make pfb_vhf     the channelizer for the VHF clock, 98.304 MHz (PFB_VHF = 1)
#   make pfb-ooc     the channelizer with its outputs alone, out of context

# Host-specific tool paths go in local.mk (not versioned), e.g.
#   IVERILOG = /opt/iverilog/bin/iverilog
#   VVP      = /opt/iverilog/bin/vvp
#   VIVADO   = /opt/vivado-launcher.sh
-include local.mk
IVERILOG ?= iverilog
VVP      ?= vvp
VIVADO   ?= vivado
PYTHON   ?= python3 -I
JOBS     ?= 8

RTL    := $(wildcard rtl/*.v) rtl/gen/rx_gain_rom.v
TABLES := rtl/gen/sincos_qw.mem rtl/gen/rx_gain_rom.v rtl/gen/tune_fir.mem rtl/gen/tune_fir_d4.mem rtl/gen/zoom_win.mem
SIMLIB := sim/models/unisim_models.v sim/axi_mem_slave.v

.PHONY: all tables sim sim-nco sim-core sim-core-pfb sim-core-pfb-hf sim-core-pfb-vhf sim-tune sim-tune-d5 sim-tune-d4 sim-fft sim-split sim-fir sim-chain sim-heal sim-ring sim-capture sim-zoom pfb pfb_vhf pfb-ooc hf vhf ci clean

all: sim

tables: $(TABLES)
# one run makes them all (grouped: make -j runs it once)
$(TABLES) &: scripts/gen_tables.py
	$(PYTHON) scripts/gen_tables.py

sim: sim-nco sim-core sim-core-pfb sim-tune sim-fft sim-split sim-fir sim-chain sim-heal sim-ring sim-capture sim-out sim-top sim-zoom

sim/out:
	mkdir -p $@

sim-nco: $(TABLES) | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_nco.vvp sim/tb_nco.v rtl/nco.v
	cd sim && $(VVP) -n out/tb_nco.vvp
	$(PYTHON) sim/analyze.py nco sim/out/nco.txt

sim-fft: | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_fft.vvp sim/tb_fft.v rtl/fft/delay_line.v rtl/fft/r22_bf.v rtl/fft/r22_tw.v rtl/fft/r22sdf_fft.v
	cd sim && $(VVP) -n out/tb_fft.vvp | tee out/tb_fft.log
	grep -q "tb_fft: PASSED" sim/out/tb_fft.log

sim-split: | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_split.vvp sim/tb_split.v rtl/fft/pfb_split.v
	cd sim && $(VVP) -n out/tb_split.vvp | tee out/tb_split.log
	grep -q "tb_split: PASSED" sim/out/tb_split.log

sim-fir: | sim/out
	scripts/pack_coef.py --check
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_fir.vvp sim/tb_fir.v rtl/fft/pfb_fir.v
	cd sim && $(VVP) -n out/tb_fir.vvp | tee out/tb_fir.log
	grep -q "tb_fir: PASSED" sim/out/tb_fir.log

PFB_RTL := rtl/fft/delay_line.v rtl/fft/r22_bf.v rtl/fft/r22_tw.v rtl/fft/r22sdf_fft.v \
           rtl/fft/pfb_split.v rtl/fft/pfb_fir.v rtl/fft/pfb_chain.v
sim-chain: | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_chain.vvp sim/tb_chain.v $(PFB_RTL)
	cd sim && $(VVP) -n out/tb_chain.vvp | tee out/tb_chain.log
	grep -q "tb_chain: PASSED" sim/out/tb_chain.log

# registers upset by a bad clock: the chain comes right by itself
sim-heal: | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_heal.vvp sim/tb_heal.v $(PFB_RTL)
	cd sim && $(VVP) -n out/tb_heal.vvp | tee out/tb_heal.log
	grep -q "tb_heal: PASSED" sim/out/tb_heal.log

# the ring writer stopped and started again in mid-frame
sim-ring: | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_ring.vvp sim/tb_ring.v rtl/axi_ring_writer.v rtl/sync_fifo.v
	cd sim && $(VVP) -n out/tb_ring.vvp | tee out/tb_ring.log
	grep -q "tb_ring: PASSED" sim/out/tb_ring.log

# the raw ADC capture, each sample its own number
sim-capture: | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_capture.vvp sim/tb_capture.v sim/axi_mem_slave.v rtl/adc_capture.v rtl/axi_ring_writer.v rtl/sync_fifo.v
	cd sim && $(VVP) -n out/tb_capture.vvp | tee out/tb_capture.log
	grep -q "tb_capture: PASSED" sim/out/tb_capture.log

sim-out: | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_out.vvp sim/tb_out.v rtl/fft/pfb_select.v rtl/fft/pfb_power.v
	cd sim && $(VVP) -n out/tb_out.vvp | tee out/tb_out.log
	grep -q "tb_out: PASSED" sim/out/tb_out.log

sim-top: | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_top.vvp sim/tb_top.v sim/axi_mem_slave.v $(PFB_RTL) \
	  rtl/fft/pfb_select.v rtl/fft/pfb_power.v rtl/fft/pfb_zoom.v rtl/fft/pfb_top.v rtl/axi_ring_writer.v rtl/sync_fifo.v
	cd sim && $(VVP) -n out/tb_top.vvp | tee out/tb_top.log
	grep -q "tb_top: PASSED" sim/out/tb_top.log
	$(PYTHON) scripts/zoom_model.py check sim/out/top_zoom_in.txt sim/out/top_zoom_out.txt

# the bins tuner alone, bit-exact against scripts/tune_model.py: the HF
# build's (decimating by 5) and the VHF build's (by 4)
sim-tune: sim-tune-d5 sim-tune-d4
sim-tune-d5: $(TABLES) | sim/out
	$(IVERILOG) -g2012 -Wall -I rtl -o sim/out/tb_tune.vvp sim/tb_tune.v rtl/fft/pfb_tune.v rtl/fft/sincos32.v
	cd sim && $(VVP) -n out/tb_tune.vvp | tee out/tb_tune.log
	grep -q "tb_tune: PASSED" sim/out/tb_tune.log
	$(PYTHON) scripts/tune_model.py check sim/out/tune_in.txt sim/out/tune_out.txt
sim-tune-d4: $(TABLES) | sim/out
	$(IVERILOG) -g2012 -Wall -I rtl -P tb_tune.DEC=4 -P 'tb_tune.COEF="../rtl/gen/tune_fir_d4.mem"' -o sim/out/tb_tune_d4.vvp sim/tb_tune.v rtl/fft/pfb_tune.v rtl/fft/sincos32.v
	cd sim && $(VVP) -n out/tb_tune_d4.vvp | tee out/tb_tune_d4.log
	grep -q "tb_tune: PASSED" sim/out/tb_tune_d4.log
	$(PYTHON) scripts/tune_model.py check sim/out/tune_in_d4.txt sim/out/tune_out_d4.txt 4

# the zoom engine alone, bit-exact against scripts/zoom_model.py
sim-zoom: $(TABLES) | sim/out
	$(IVERILOG) -g2012 -Wall -o sim/out/tb_zoom.vvp sim/tb_zoom.v rtl/fft/pfb_zoom.v
	cd sim && $(VVP) -n out/tb_zoom.vvp | tee out/tb_zoom.log
	grep -q "tb_zoom: PASSED" sim/out/tb_zoom.log
	$(PYTHON) scripts/zoom_model.py check sim/out/zoom_in.txt sim/out/zoom_out.txt

sim-core-pfb: sim-core-pfb-hf sim-core-pfb-vhf
sim-core-pfb-hf: $(TABLES) | sim/out
	$(IVERILOG) -g2012 -Wall -I rtl -o sim/out/tb_core_pfb.vvp sim/tb_core_pfb.v $(SIMLIB) $(RTL) \
	  $(PFB_RTL) rtl/fft/pfb_select.v rtl/fft/pfb_power.v rtl/fft/pfb_zoom.v rtl/fft/pfb_top.v rtl/fft/pfb_tune.v rtl/fft/sincos32.v
	cd sim && $(VVP) -n out/tb_core_pfb.vvp | tee out/tb_core_pfb.log
	grep -q "tb_core_pfb: PASSED" sim/out/tb_core_pfb.log
sim-core-pfb-vhf: $(TABLES) | sim/out
	$(IVERILOG) -g2012 -Wall -I rtl -P tb_core_pfb.VHF=1 -P 'tb_core_pfb.TCOEF="../rtl/gen/tune_fir_d4.mem"' \
	  -o sim/out/tb_core_pfb_vhf.vvp sim/tb_core_pfb.v $(SIMLIB) $(RTL) \
	  $(PFB_RTL) rtl/fft/pfb_select.v rtl/fft/pfb_power.v rtl/fft/pfb_zoom.v rtl/fft/pfb_top.v rtl/fft/pfb_tune.v rtl/fft/sincos32.v
	cd sim && $(VVP) -n out/tb_core_pfb_vhf.vvp | tee out/tb_core_pfb_vhf.log
	grep -q "tb_core_pfb: PASSED" sim/out/tb_core_pfb_vhf.log

sim-core: $(TABLES) | sim/out
	$(IVERILOG) -g2012 -Wall -I rtl -o sim/out/tb_core.vvp sim/tb_core.v $(SIMLIB) $(RTL)
	cd sim && $(VVP) -n out/tb_core.vvp | tee out/tb_core.log
	grep -q "tb_core: PASSED" sim/out/tb_core.log
	$(PYTHON) sim/analyze.py rx  sim/out/rx_mem.txt 5 0:7.073e6 1:7.0775e6 11:14.2e6
	$(PYTHON) sim/analyze.py rx  sim/out/rx_mem2.txt 5 0:7.073e6 1:7.0775e6 11:14.2e6
	$(PYTHON) sim/analyze.py wf  sim/out/wf0_mem.txt 4 6.0745e6
	$(PYTHON) sim/analyze.py wf  sim/out/wf1_mem.txt 1 12.2005e6

# the channelizer with its outputs alone (out of context): resources and timing
pfb-ooc:
	mkdir -p build
	$(VIVADO) -mode batch -nojournal -log build/pfb-ooc.log -source vivado/synth_pfb.tcl -tclargs $(JOBS)

hf vhf pfb pfb_vhf: $(TABLES)
	mkdir -p build
	$(VIVADO) -mode batch -nojournal -log build/$@.log -source vivado/build.tcl -tclargs $@ $(JOBS)

ci:
	scripts/ci-build.sh

clean:
	rm -rf sim/out build .Xil
