#!/usr/bin/env bash
#
# organize-photos.sh
#
# Extracts images from zip files, converts HEIC to JPEG, and renames all
# images based on the date they were taken (with sequence numbers for
# same-day photos).
#
# Usage: ./organize-photos.sh [directory]
#        If no directory specified, uses current directory.
#
# Requirements: exiftool, sips (macOS built-in)
#

set -euo pipefail

# Configuration
JPEG_QUALITY=90
OUTPUT_SUBDIR="organized"
DRY_RUN=false
KEEP_ORIGINALS=false

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS] [directory]

Organize photos by extracting from zips, converting HEIC to JPEG, and
renaming by date taken.

Options:
    -d, --dry-run       Show what would be done without making changes
    -k, --keep          Keep original files (don't delete after processing)
    -o, --output DIR    Output subdirectory name (default: "organized")
    -q, --quality N     JPEG quality 1-100 (default: 90)
    -h, --help          Show this help message

Examples:
    $(basename "$0") ~/Photos
    $(basename "$0") --dry-run .
    $(basename "$0") -k -o renamed ~/Downloads/photos
EOF
    exit 0
}

log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[OK]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

# Check for required dependencies
check_dependencies() {
    local missing=()

    if ! command -v exiftool &>/dev/null; then
        missing+=("exiftool")
    fi

    if ! command -v sips &>/dev/null; then
        missing+=("sips (macOS only)")
    fi

    if ! command -v unzip &>/dev/null; then
        missing+=("unzip")
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required dependencies: ${missing[*]}"
        echo ""
        echo "Install with:"
        echo "  brew install exiftool    # for exiftool"
        echo "  sips is built into macOS"
        exit 1
    fi

    log_success "All dependencies found"
}

# Parse command line arguments
parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            -d|--dry-run)
                DRY_RUN=true
                shift
                ;;
            -k|--keep)
                KEEP_ORIGINALS=true
                shift
                ;;
            -o|--output)
                OUTPUT_SUBDIR="$2"
                shift 2
                ;;
            -q|--quality)
                JPEG_QUALITY="$2"
                shift 2
                ;;
            -h|--help)
                usage
                ;;
            -*)
                log_error "Unknown option: $1"
                usage
                ;;
            *)
                TARGET_DIR="$1"
                shift
                ;;
        esac
    done
}

# Extract HEIC/JPG images from zip files
extract_zips() {
    local dir="$1"
    local extracted=0

    log_info "Looking for zip files..."

    shopt -s nullglob
    local zips=("$dir"/*.zip "$dir"/*.ZIP)
    shopt -u nullglob

    if [[ ${#zips[@]} -eq 0 ]]; then
        log_info "No zip files found"
        return 0
    fi

    log_info "Found ${#zips[@]} zip file(s)"

    for zipfile in "${zips[@]}"; do
        log_info "Extracting: $(basename "$zipfile")"

        if $DRY_RUN; then
            unzip -l "$zipfile" 2>/dev/null | grep -iE '\.(heic|jpg|jpeg|png)$' || true
        else
            # Extract only image files, flatten directory structure (-j)
            unzip -j -o -q "$zipfile" '*.heic' '*.HEIC' '*.jpg' '*.JPG' '*.jpeg' '*.JPEG' '*.png' '*.PNG' -d "$dir" 2>/dev/null || true
            ((extracted++)) || true
        fi
    done

    log_success "Extracted images from $extracted zip file(s)"
}

# Convert HEIC files to JPEG
convert_heic() {
    local dir="$1"
    local converted=0
    local failed=0

    log_info "Looking for HEIC files..."

    shopt -s nullglob
    local heics=("$dir"/*.heic "$dir"/*.HEIC)
    shopt -u nullglob

    if [[ ${#heics[@]} -eq 0 ]]; then
        log_info "No HEIC files found"
        return 0
    fi

    log_info "Found ${#heics[@]} HEIC file(s) to convert"

    for heic in "${heics[@]}"; do
        local basename="${heic%.*}"
        local output="${basename}.jpg"

        # Handle filename conflicts
        if [[ -f "$output" ]]; then
            local counter=1
            while [[ -f "${basename}_${counter}.jpg" ]]; do
                ((counter++))
            done
            output="${basename}_${counter}.jpg"
            log_warn "Output exists, using: $(basename "$output")"
        fi

        if $DRY_RUN; then
            echo "  Would convert: $(basename "$heic") -> $(basename "$output")"
        else
            if sips -s format jpeg -s formatOptions "$JPEG_QUALITY" "$heic" --out "$output" &>/dev/null; then
                ((converted++)) || true
            else
                log_error "Failed to convert: $(basename "$heic")"
                ((failed++)) || true
            fi
        fi
    done

    log_success "Converted $converted HEIC file(s)"
    [[ $failed -gt 0 ]] && log_warn "Failed to convert $failed file(s)"
}

# Get the date taken from an image file
get_date_taken() {
    local file="$1"
    local date

    # Try DateTimeOriginal first, then CreateDate, then FileModifyDate
    date=$(exiftool -DateTimeOriginal -CreateDate -FileModifyDate -s3 -d "%Y-%m-%d %H:%M:%S" "$file" 2>/dev/null | head -1)

    if [[ -z "$date" || "$date" == "-" ]]; then
        return 1
    fi

    echo "$date"
}

# Rename images by date taken
rename_by_date() {
    local dir="$1"
    local output_dir="$dir/$OUTPUT_SUBDIR"
    local processed=0
    local skipped=0

    log_info "Collecting image files and dates..."

    # Create temp file for sorting
    local tmpfile
    tmpfile=$(mktemp)
    trap "rm -f '$tmpfile'" EXIT

    # Collect all JPG/JPEG/PNG files with their dates
    shopt -s nullglob
    local images=("$dir"/*.jpg "$dir"/*.JPG "$dir"/*.jpeg "$dir"/*.JPEG "$dir"/*.png "$dir"/*.PNG)
    shopt -u nullglob

    if [[ ${#images[@]} -eq 0 ]]; then
        log_warn "No image files found to rename"
        return 0
    fi

    log_info "Found ${#images[@]} image file(s)"

    for img in "${images[@]}"; do
        local date
        if date=$(get_date_taken "$img"); then
            printf "%s\t%s\n" "$date" "$img" >> "$tmpfile"
        else
            log_warn "No date found for: $(basename "$img"), using file modification time"
            date=$(stat -f "%Sm" -t "%Y-%m-%d %H:%M:%S" "$img" 2>/dev/null || date -r "$img" "+%Y-%m-%d %H:%M:%S")
            printf "%s\t%s\n" "$date" "$img" >> "$tmpfile"
        fi
    done

    # Sort by date
    sort -o "$tmpfile" "$tmpfile"

    # Create output directory
    if ! $DRY_RUN; then
        mkdir -p "$output_dir"
    fi

    log_info "Renaming files by date..."

    # Use a counter file approach for portability (works with old bash)
    local counter_dir
    counter_dir=$(mktemp -d)
    trap "rm -rf '$counter_dir'" EXIT

    while IFS=$'\t' read -r datetime filepath; do
        local date_part="${datetime%% *}"
        local ext="${filepath##*.}"
        ext=$(echo "$ext" | tr '[:upper:]' '[:lower:]')

        # Get or initialize counter for this date using files
        local counter_file="$counter_dir/$date_part"
        local counter=0
        if [[ -f "$counter_file" ]]; then
            counter=$(cat "$counter_file")
        fi
        ((counter++)) || true
        echo "$counter" > "$counter_file"

        local newname
        newname=$(printf "%s_%03d.%s" "$date_part" "$counter" "$ext")

        if $DRY_RUN; then
            echo "  $(basename "$filepath") -> $newname"
        else
            cp "$filepath" "$output_dir/$newname"
        fi

        ((processed++)) || true
    done < "$tmpfile"

    log_success "Processed $processed file(s) -> $output_dir/"

    # Show summary of dates with multiple photos
    echo ""
    log_info "Summary of photos per date:"
    for counter_file in "$counter_dir"/*; do
        if [[ -f "$counter_file" ]]; then
            local date_part
            date_part=$(basename "$counter_file")
            local count
            count=$(cat "$counter_file")
            if [[ $count -gt 1 ]]; then
                echo "  $date_part: $count photos"
            fi
        fi
    done | sort
}

# Clean up original files
cleanup_originals() {
    local dir="$1"

    if $KEEP_ORIGINALS; then
        log_info "Keeping original files (--keep specified)"
        return 0
    fi

    if $DRY_RUN; then
        log_info "Would remove original HEIC, ZIP files and source images"
        return 0
    fi

    log_info "Cleaning up original files..."

    shopt -s nullglob

    # Remove HEIC files
    local heics=("$dir"/*.heic "$dir"/*.HEIC)
    if [[ ${#heics[@]} -gt 0 ]]; then
        rm -f "${heics[@]}"
        log_success "Removed ${#heics[@]} HEIC file(s)"
    fi

    # Remove ZIP files
    local zips=("$dir"/*.zip "$dir"/*.ZIP)
    if [[ ${#zips[@]} -gt 0 ]]; then
        rm -f "${zips[@]}"
        log_success "Removed ${#zips[@]} ZIP file(s)"
    fi

    # Remove original image files (but not the organized ones)
    local images=("$dir"/*.jpg "$dir"/*.JPG "$dir"/*.jpeg "$dir"/*.JPEG "$dir"/*.png "$dir"/*.PNG)
    if [[ ${#images[@]} -gt 0 ]]; then
        rm -f "${images[@]}"
        log_success "Removed ${#images[@]} original image file(s)"
    fi

    shopt -u nullglob
}

# Check for potential duplicates
check_duplicates() {
    local dir="$1/$OUTPUT_SUBDIR"

    if [[ ! -d "$dir" ]]; then
        return 0
    fi

    log_info "Checking for potential duplicates (same size)..."

    local dupes
    dupes=$(find "$dir" -type f -name "*.jpg" -exec ls -l {} \; 2>/dev/null | \
            awk '{print $5}' | sort | uniq -d)

    if [[ -n "$dupes" ]]; then
        log_warn "Potential duplicates found (files with same size):"
        for size in $dupes; do
            find "$dir" -type f -size "${size}c" -name "*.jpg" 2>/dev/null | \
                while read -r f; do echo "  $(basename "$f") ($size bytes)"; done
        done
    fi
}

# Main function
main() {
    echo "========================================"
    echo "  Photo Organizer"
    echo "========================================"
    echo ""

    # Parse arguments
    TARGET_DIR="."
    parse_args "$@"

    # Resolve to absolute path
    TARGET_DIR=$(cd "$TARGET_DIR" && pwd)

    log_info "Target directory: $TARGET_DIR"
    log_info "Output subdirectory: $OUTPUT_SUBDIR"
    log_info "JPEG quality: $JPEG_QUALITY"
    $DRY_RUN && log_warn "DRY RUN MODE - no changes will be made"
    $KEEP_ORIGINALS && log_info "Will keep original files"
    echo ""

    # Check dependencies
    check_dependencies
    echo ""

    # Verify directory exists
    if [[ ! -d "$TARGET_DIR" ]]; then
        log_error "Directory does not exist: $TARGET_DIR"
        exit 1
    fi

    # Change to target directory
    cd "$TARGET_DIR"

    # Step 1: Extract from zips
    extract_zips "$TARGET_DIR"
    echo ""

    # Step 2: Convert HEIC to JPEG
    convert_heic "$TARGET_DIR"
    echo ""

    # Step 3: Rename by date
    rename_by_date "$TARGET_DIR"
    echo ""

    # Step 4: Check for duplicates
    if ! $DRY_RUN; then
        check_duplicates "$TARGET_DIR"
        echo ""
    fi

    # Step 5: Cleanup
    cleanup_originals "$TARGET_DIR"
    echo ""

    log_success "Done!"

    if ! $DRY_RUN; then
        echo ""
        echo "Organized photos are in: $TARGET_DIR/$OUTPUT_SUBDIR"
        echo "Total files: $(ls -1 "$TARGET_DIR/$OUTPUT_SUBDIR" 2>/dev/null | wc -l | tr -d ' ')"
    fi
}

main "$@"
