: "${TUR_WHEEL_DIR:="dist"}"
: "${TUR_AUTO_BUILD_WHEEL:=true}"
: "${TUR_AUTO_AUDIT_WHEEL:=false}"
: "${TUR_AUTO_ELF_CLEAN_WHEEL:=true}"
: "${TUR_AUDIT_WHEEL_NO_LIBS:=false}"
: "${TUR_PACKAGE_WHEEL_LICENSE:=true}"
: "${TUR_LIB_LICENSE_JSON:=""}"

tur_install_wheel_license() {
	return
}

tur_update_record_file_of_wheel() {
	local filepath="$(realpath "$1")"
	local filename="$(basename "$filepath")"

	# Run script to update RECORD file
	build-python "$TERMUX_SCRIPTDIR/common-files/audit-and-update-record-for-wheel.py" \
		-v "$filepath"

	# Override the wheel
	mv "wheelhouse/$filename" "$filepath"
}

tur_audit_and_repair_wheel() {
	local filepath="$(realpath "$1")"
	local filename="$(basename "$filepath")"

	# Make sure patchelf is installed
	if ! command -v patchelf >/dev/null 2>&1; then
		env -i PATH="$PATH" sudo apt update
		env -i PATH="$PATH" sudo apt install -y patchelf
	fi

	# Run script to package libs
	build-python "$TERMUX_SCRIPTDIR/common-files/audit-and-repair-wheel.py" \
		-v --no-update-tags --lib-sdir="-libs" "$filepath"

	# Override the wheel
	mv "wheelhouse/$filename" "$filepath"
}

tur_check_libs_and_licenses_for_wheel() {
	local filepath="$(realpath "$1")"
	local filename="$(basename "$filepath")"

	# Run script to check the libs and licenses
	local -a _args=("--lib-sdir=-libs")
	if [ "$TUR_AUDIT_WHEEL_NO_LIBS" != "false" ]; then
		_args+=("--ensure-no-libs")
	fi
	if [ "$TUR_LIB_LICENSE_JSON" == "force-skipped" ]; then
		echo "Force skip the checks for libs and licenses"
	elif [ "$TUR_LIB_LICENSE_JSON" != "" ]; then
		_args+=("--json" "$TUR_LIB_LICENSE_JSON" "--check-libs")
		if [ "$TUR_PACKAGE_WHEEL_LICENSE" != "false" ]; then
			_args+=("--check-licenses")
		fi
	elif [ "$TUR_AUDIT_WHEEL_NO_LIBS" == "false" ]; then
		termux_error_exit "Must check libs and licenses after install"
	fi
	build-python "$TERMUX_SCRIPTDIR/common-files/audit-and-update-record-for-wheel.py" \
		-v "${_args[@]}" "$filepath"

	# Override the wheel with updated RECORD
	mv "wheelhouse/$filename" "$filepath"
}

tur_package_wheel_license() {
	local filepath="$(realpath "$1")"
	local filename="$(basename "$filepath")"
	local whl_name="$(echo "$filename" | cut -d'-' -f1)"

	# Make a workspace and enter it
	local work_dir="$(mktemp -d)"
	pushd "$work_dir"

	# Wheel file is actually a zip file, unzip it first.
	unzip -q "$filepath"

	# Run package license
	mkdir -p "$whl_name-licenses"
	pushd "$whl_name-licenses"
	tur_install_wheel_license
	popd # $whl_name-licenses

	# Only re-zip when licenses were actually installed
	if [ -n "$(ls -A "$whl_name-licenses")" ]; then
		zip -q -r "$filepath.tmp" .
		mv -f "$filepath.tmp" "$filepath"
		popd # $work_dir
		rm -rf "$work_dir"
		tur_update_record_file_of_wheel "$filepath"
	else
		popd # $work_dir
		rm -rf "$work_dir"
	fi
}

tur_elf_cleaner_for_wheel() {
	local filepath="$(realpath "$1")"

	# Make a workspace and enter it
	local work_dir="$(mktemp -d)"
	pushd "$work_dir"

	# Wheel file is actually a zip file, unzip it first.
	unzip -q "$filepath"

	# Run elf-cleaner in the workspace
	find . -type f -print0 | xargs -r -0 \
			"$TERMUX_ELF_CLEANER" --api-level "$TERMUX_PKG_API_LEVEL"

	# Re-zip the file cleanly
	zip -q -r "$filepath.tmp" .
	mv -f "$filepath.tmp" "$filepath"

	# Clean up the workspace
	popd # $work_dir
	rm -rf "$work_dir"

	# Update RECORD file
	tur_update_record_file_of_wheel "$filepath"
}

tur_normalize_android_wheel_platform_tag() {
	local filepath="$(realpath "$1")"
	local dirpath="$(dirname "$filepath")"
	local filename="$(basename "$filepath")"
	local old_plat="" new_plat=""

	if [[ "$filename" == *-abi3-* ]]; then
		termux_error_exit "Unsupported abi3 wheel: $filename"
	fi

	# Normalize Android wheel platform tags to the expected ABI naming.
	case "$filename" in
		*-android_aarch64.whl)
			old_plat="android_aarch64"
			new_plat="android_${TERMUX_PKG_API_LEVEL}_arm64_v8a"
			;;
		*-android_arm64_v8a.whl)
			old_plat="android_arm64_v8a"
			new_plat="android_${TERMUX_PKG_API_LEVEL}_arm64_v8a"
			;;
		*-android_arm.whl)
			old_plat="android_arm"
			new_plat="android_${TERMUX_PKG_API_LEVEL}_armeabi_v7a"
			;;
		*-android_armeabi_v7a.whl)
			old_plat="android_armeabi_v7a"
			new_plat="android_${TERMUX_PKG_API_LEVEL}_armeabi_v7a"
			;;
		*-android_i686.whl)
			old_plat="android_i686"
			new_plat="android_${TERMUX_PKG_API_LEVEL}_x86"
			;;
		*-android_x86.whl)
			old_plat="android_x86"
			new_plat="android_${TERMUX_PKG_API_LEVEL}_x86"
			;;
		*-android_x86_64.whl)
			old_plat="android_x86_64"
			new_plat="android_${TERMUX_PKG_API_LEVEL}_x86_64"
			;;
	esac

	if [ -n "$old_plat" ]; then
		local normalized_name="${filename%-${old_plat}.whl}-${new_plat}.whl"
		if [ "$normalized_name" != "$filename" ]; then
			mv "$filepath" "$dirpath/$normalized_name"
			filepath="$dirpath/$normalized_name"

			# Keep *.dist-info/WHEEL Tag header in sync with the normalized filename
			local work_dir="$(mktemp -d)"
			(
				cd "$work_dir"
				unzip -q "$filepath"
				local wheel_meta
				shopt -s nullglob
				for wheel_meta in *.dist-info/WHEEL; do
					sed -i -E "s|^(Tag: .*)-${old_plat}\$|\1-${new_plat}|" "$wheel_meta"
				done
				shopt -u nullglob
				zip -q -r "$filepath.tmp" .
				mv -f "$filepath.tmp" "$filepath"
			) >&2
			rm -rf "$work_dir"
			tur_update_record_file_of_wheel "$filepath" >&2
		fi
	fi

	echo "$filepath"
}

tur_build_wheel() {
	pushd "$TERMUX_PKG_BUILDDIR"

	# Build wheel if needed
	if [ "$TUR_AUTO_BUILD_WHEEL" != "false" ]; then
		pip install wheel
		python setup.py bdist_wheel
	fi

	# Install auditwheel for build-pip if missing
	if ! build-python -c 'import auditwheel' >/dev/null 2>&1; then
		build-pip install 'auditwheel<6'
	fi

	shopt -s nullglob
	local -a _wheels=("$TERMUX_PKG_BUILDDIR"/$TUR_WHEEL_DIR/*.whl)
	shopt -u nullglob

	if [ "${#_wheels[@]}" -eq 0 ]; then
		termux_error_exit "No wheel files found in $TERMUX_PKG_BUILDDIR/$TUR_WHEEL_DIR"
	fi

	local _expected_version="${TERMUX_PKG_VERSION#*:}"
	local -a _built_wheels=()
	local _whl _whl_name _whl_version
	for _whl in "${_wheels[@]}"; do
		_whl="$(tur_normalize_android_wheel_platform_tag "$_whl")"

		# Check wheel version
		# The python wheel is constructed with `{name}-{version}(-{build})?-{py}-{abi}-{platform}`
		_whl_name="$(basename "$_whl")"
		_whl_version="$(echo "$_whl_name" | cut -d'-' -f2)"
		if [ "$_whl_version" != "$_expected_version" ]; then
			termux_error_exit "Version mismatch: Expected $_expected_version, got $_whl_version."
		fi

		# Audit wheel if needed
		if [ "$TUR_AUTO_AUDIT_WHEEL" != "false" ]; then
			tur_audit_and_repair_wheel "$_whl"
		fi

		# Package license if needed
		if [ "$TUR_PACKAGE_WHEEL_LICENSE" != "false" ]; then
			tur_package_wheel_license "$_whl"
		fi

		# Run elf-cleaner for wheel if needed
		if [ "$TUR_AUTO_ELF_CLEAN_WHEEL" != "false" ]; then
			tur_elf_cleaner_for_wheel "$_whl"
		fi

		# Finally, check libs and licenses if needed, and update RECORD file
		tur_check_libs_and_licenses_for_wheel "$_whl"

		_built_wheels+=("$_whl")
	done

	# Copy wheels to output
	mkdir -p "$TERMUX_SCRIPTDIR/output"
	cp "${_built_wheels[@]}" "$TERMUX_SCRIPTDIR/output/"
	popd # $TERMUX_PKG_BUILDDIR
}

termux_step_post_massage() {
	tur_build_wheel
}
