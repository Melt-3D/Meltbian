# Kernel options for the Melta MK1 printer host (BTT CB1).

function custom_kernel_config__melta_cb1() {
	# BTT TFT35 SPI display: fbtft driver from patches.armbian, off in the sunxi64 config.
	opts_m+=("FB_TFT_ST7796S")
}
