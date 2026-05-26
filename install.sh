#!/bin/bash

################################################################################
# Voice-to-Text Installation Script for Arch Linux
#
# Automates the setup of voice-to-text with whisper.cpp on Hyprland
# Run: bash install.sh
################################################################################

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="$HOME/.local/bin"
MODEL_DIR="$HOME/.local/share/whisper.cpp"
SCRIPT_NAME="voice2text"
SCRIPT_SOURCE="$SCRIPT_DIR/voice2text.sh"
STREAM_SCRIPT_NAME="voice2text-stream"
STREAM_SCRIPT_SOURCE="$SCRIPT_DIR/voice2text-stream.sh"

################################################################################
# Utility Functions
################################################################################

print_header() {
    echo -e "${BLUE}=== $1 ===${NC}"
}

print_success() {
    echo -e "${GREEN}✓ $1${NC}"
}

print_error() {
    echo -e "${RED}✗ $1${NC}"
}

print_warning() {
    echo -e "${YELLOW}⚠ $1${NC}"
}

print_info() {
    echo -e "${BLUE}ℹ $1${NC}"
}

confirm() {
    local prompt="$1"
    local response
    read -p "$(echo -e "${YELLOW}${prompt}${NC}")" -n 1 -r response
    echo
    [[ "$response" =~ ^[Yy]$ ]]
}

check_command() {
    if command -v "$1" &> /dev/null; then
        print_success "$1 is installed"
        return 0
    else
        print_warning "$1 is not installed"
        return 1
    fi
}

################################################################################
# Installation Steps
################################################################################

step_welcome() {
    clear
    print_header "Voice-to-Text Setup for Hyprland"
    echo ""
    echo "This script will install:"
    echo "  • voice2text script (toggle mic → clipboard)"
    echo "  • voice2text-stream script (mic + desktop, chunked → ~/recordings/whisper-recordings/YYYY-MM-DD/transcript_N.txt)"
    echo "  • whisper.cpp (built statically from source)"
    echo "  • whisper.cpp small.en quantized model (~500MB)"
    echo "  • Dependencies (ffmpeg, wtype, etc.)"
    echo ""
    echo "Estimated time: 5-10 minutes"
    echo "Required disk space: ~2GB"
    echo ""
    
    if ! confirm "Continue with installation? (y/n) "; then
        print_error "Installation cancelled"
        exit 0
    fi
}

step_check_system() {
    print_header "Checking System Requirements"
    
    # Check if on Arch Linux
    if ! grep -q "Arch" /etc/os-release 2>/dev/null; then
        print_warning "Not running Arch Linux (detection may be incorrect)"
    else
        print_success "Arch Linux detected"
    fi
    
    # Check if Hyprland is installed
    if check_command "Hyprland"; then
        print_success "Hyprland is installed"
    else
        print_warning "Hyprland not detected (you may be using it without being in PATH)"
    fi
    
    # Check CPU cores
    local cores
    cores=$(nproc)
    print_info "CPU cores detected: $cores"
    
    # Check available disk space in home
    local available
    available=$(df -BG "$HOME" | tail -1 | awk '{print $4}' | sed 's/G//')
    print_info "Available disk space in home: ${available}GB"
    
    if [[ $available -lt 3 ]]; then
        print_error "Insufficient disk space (need ~2GB, have ~${available}GB)"
        exit 1
    fi
    
    echo ""
}

step_install_dependencies() {
    print_header "Installing Dependencies"
    
    # Note: Removed rust/cargo and added wtype, wget, and curl directly
    local packages=(
        "base-devel:for compilation"
        "git:for cloning repositories"
        "ffmpeg:for audio recording"
        "wtype:Wayland text injection tool"
        "libnotify:for desktop notifications"
        "wget:for downloading models"
        "curl:for downloading models"
        "vulkan-headers:for Vulkan compilation"
        "vulkan-icd-loader:Vulkan runtime"
        "vulkan-intel:Intel Vulkan drivers"
        "shaderc:for Vulkan shader compilation"
    )
    
    local to_install=()
    
    for pkg in "${packages[@]}"; do
        IFS=':' read -r name desc <<< "$pkg"
        if ! pacman -Q "$name" &>/dev/null 2>&1; then
            to_install+=("$name")
            print_warning "$name not installed ($desc)"
        else
            print_success "$name already installed"
        fi
    done
    
    if [[ ${#to_install[@]} -gt 0 ]]; then
        echo ""
        print_info "Installing packages: ${to_install[*]}"
        
        # We need sudo here to install via pacman
        if sudo pacman -Sy --noconfirm "${to_install[@]}"; then
            print_success "Dependencies installed"
        else
            print_error "Failed to install dependencies"
            exit 1
        fi
    else
        print_success "All dependencies already installed"
    fi
    
    echo ""
}

step_build_whisper_cpp() {
    print_header "Building whisper.cpp"
    
    if [[ -x "$INSTALL_DIR/whisper.cpp" ]]; then
        print_success "whisper.cpp is already installed"
        
        # Check if the existing binary is broken (missing shared libraries)
        if ldd "$INSTALL_DIR/whisper.cpp" 2>&1 | grep -q "not found"; then
            print_warning "Existing whisper.cpp is broken (missing shared libraries)."
            print_info "Forcing a rebuild to fix it..."
        else
            if ! confirm "Rebuild whisper.cpp? (y/n) "; then
                return 0
            fi
        fi
    fi
    
    print_info "Cloning whisper.cpp repository..."
    
    local whisper_dir
    whisper_dir=$(mktemp -d)
    
    if git clone https://github.com/ggerganov/whisper.cpp.git "$whisper_dir" 2>/dev/null; then
        cd "$whisper_dir"
        
        print_info "Building whisper.cpp statically in: $whisper_dir"
        print_info "Compiling with Vulkan GPU support (this may take a few minutes)..."
        
        # Use CMake to explicitly force a static build with Vulkan enabled
        if cmake -B build -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release -DGGML_VULKAN=1 > /dev/null 2>&1; then
            if cmake --build build -j "$(nproc)" > /dev/null 2>&1; then
                
                local binary_path=""
                
                # Check common CMake output locations
                for possible_path in "$whisper_dir/build/bin/whisper-cli" "$whisper_dir/build/bin/main" "$whisper_dir/build/whisper-cli" "$whisper_dir/build/main"; do
                    if [[ -f "$possible_path" ]]; then
                        binary_path="$possible_path"
                        break
                    fi
                done
                
                # Fallback: search the entire directory for the executable
                if [[ -z "$binary_path" ]]; then
                    binary_path=$(find "$whisper_dir" -type f \( -name "whisper-cli" -o -name "main" \) -executable | head -n 1)
                fi
                
                if [[ -z "$binary_path" ]]; then
                    print_error "Build succeeded but executable ('whisper-cli' or 'main') not found anywhere"
                    exit 1
                fi
                
                print_info "Found executable at: $binary_path"
                
                # Create install directory
                mkdir -p "$INSTALL_DIR"
                
                if cp "$binary_path" "$INSTALL_DIR/whisper.cpp"; then
                    chmod +x "$INSTALL_DIR/whisper.cpp"
                    print_success "whisper.cpp built and installed to $INSTALL_DIR/whisper.cpp"
                    
                    # Verify
                    if "$INSTALL_DIR/whisper.cpp" --help > /dev/null 2>&1; then
                        print_success "whisper.cpp verification successful"
                    else
                        print_warning "Binary was copied but verification failed - it may still work"
                    fi
                else
                    print_error "Failed to copy whisper.cpp binary"
                    exit 1
                fi
            else
                print_error "Failed to build whisper.cpp (cmake --build failed)"
                exit 1
            fi
        else
            print_error "Failed to configure whisper.cpp (cmake setup failed)"
            exit 1
        fi
        
        rm -rf "$whisper_dir"
    else
        print_error "Failed to clone whisper.cpp repository"
        exit 1
    fi
    
    echo ""
}

step_download_model() {
    print_header "Downloading whisper.cpp Model"
    
    mkdir -p "$MODEL_DIR"
    
    local model_file="$MODEL_DIR/ggml-small.en-q5_1.bin"
    
    if [[ -f "$model_file" ]]; then
        print_success "Model already downloaded ($(du -h "$model_file" | cut -f1))"
        
        if ! confirm "Re-download model? (y/n) "; then
            return 0
        fi
    fi
    
    print_info "Downloading small.en quantized model (~500MB)..."
    print_info "This may take a few minutes..."
    echo ""
    
    local whisper_tmp
    whisper_tmp=$(mktemp -d)
    
    if git clone https://github.com/ggerganov/whisper.cpp.git "$whisper_tmp" 2>/dev/null; then
        cd "$whisper_tmp"
        
        if bash ./models/download-ggml-model.sh small.en; then
            if cp models/ggml-small.en-q5_1.bin "$model_file"; then
                chmod 644 "$model_file"
                print_success "Model installed to $MODEL_DIR/"
                print_info "Model size: $(du -h "$model_file" | cut -f1)"
            else
                print_error "Failed to copy model file"
                exit 1
            fi
        else
            print_error "Failed to download model"
            exit 1
        fi
        
        rm -rf "$whisper_tmp"
    else
        print_error "Failed to clone whisper.cpp repository (check internet connection)"
        exit 1
    fi
    
    echo ""
}

step_install_script() {
    print_header "Installing voice2text Scripts"
    
    if [[ ! -f "$SCRIPT_SOURCE" ]]; then
        print_error "Script source not found: $SCRIPT_SOURCE"
        print_info "Make sure voice2text.sh is in the same directory you are running install.sh from"
        exit 1
    fi
    if [[ ! -f "$STREAM_SCRIPT_SOURCE" ]]; then
        print_error "Script source not found: $STREAM_SCRIPT_SOURCE"
        print_info "Make sure voice2text-stream.sh is in the same directory you are running install.sh from"
        exit 1
    fi
    
    mkdir -p "$INSTALL_DIR"
    
    if cp "$SCRIPT_SOURCE" "$INSTALL_DIR/$SCRIPT_NAME"; then
        chmod +x "$INSTALL_DIR/$SCRIPT_NAME"
        print_success "Installed $INSTALL_DIR/$SCRIPT_NAME"
    else
        print_error "Failed to copy voice2text script"
        exit 1
    fi
    
    if cp "$STREAM_SCRIPT_SOURCE" "$INSTALL_DIR/$STREAM_SCRIPT_NAME"; then
        chmod +x "$INSTALL_DIR/$STREAM_SCRIPT_NAME"
        print_success "Installed $INSTALL_DIR/$STREAM_SCRIPT_NAME"
    else
        print_error "Failed to copy voice2text-stream script"
        exit 1
    fi
    
    echo ""
}

step_test_setup() {
    print_header "Testing Setup"
    print_info "Checking installation paths..."
    
    local issues=0
    
    if [[ ! -x "$INSTALL_DIR/whisper.cpp" ]]; then
        print_error "whisper.cpp not found at $INSTALL_DIR/whisper.cpp"
        ((issues++))
    else
        print_success "whisper.cpp executable found"
    fi
    
    if [[ ! -f "$MODEL_DIR/ggml-small.en-q5_1.bin" ]]; then
        print_error "Model not found at $MODEL_DIR/ggml-small.en-q5_1.bin"
        ((issues++))
    else
        print_success "Model file found"
    fi
    
    if ! command -v wtype &> /dev/null; then
        print_error "wtype not in PATH"
        ((issues++))
    else
        print_success "wtype found in PATH"
    fi
    
    if ! command -v ffmpeg &> /dev/null; then
        print_error "ffmpeg not found"
        ((issues++))
    else
        print_success "Audio recording tool found"
    fi
    
    if [[ $issues -gt 0 ]]; then
        print_error "Setup test found $issues issue(s)"
        echo ""
        return 1
    else
        print_success "All installation checks passed!"
    fi
    
    echo ""
}

step_hyprland_config() {
    print_header "Hyprland Configuration"
    
    print_info "To use the voice-to-text scripts, add lines like these to ~/.config/hypr/hyprland.conf:"
    echo ""
    echo -e "${YELLOW}bind = SUPER, V, exec, $INSTALL_DIR/$SCRIPT_NAME${NC}"
    echo -e "${YELLOW}bind = SUPER SHIFT, V, exec, $INSTALL_DIR/$STREAM_SCRIPT_NAME${NC}"
    echo ""
    print_info "Adjust keys as you like; use a different combo for stream vs clipboard mode."
    echo ""
    
    if [[ -f "$HOME/.config/hypr/hyprland.conf" ]]; then
        if grep -q "voice2text-stream" "$HOME/.config/hypr/hyprland.conf"; then
            print_warning "hyprland.conf already mentions voice2text-stream"
        elif grep -q "voice2text\|Voice" "$HOME/.config/hypr/hyprland.conf"; then
            print_warning "hyprland.conf already contains a voice2text binding (add stream bind manually if needed)"
        else
            if confirm "Add voice2text bindings to hyprland.conf now? (y/n) "; then
                echo "" >> "$HOME/.config/hypr/hyprland.conf"
                echo "# Voice-to-Text keybindings" >> "$HOME/.config/hypr/hyprland.conf"
                echo "bind = SUPER, V, exec, $INSTALL_DIR/$SCRIPT_NAME" >> "$HOME/.config/hypr/hyprland.conf"
                echo "bind = SUPER SHIFT, V, exec, $INSTALL_DIR/$STREAM_SCRIPT_NAME" >> "$HOME/.config/hypr/hyprland.conf"
                print_success "Bindings added to hyprland.conf"
                print_info "Reload Hyprland to apply changes"
            fi
        fi
    fi
    echo ""
}

step_finalize() {
    print_header "Installation Complete!"
    echo ""
    print_success "voice-to-text has been successfully installed"
    echo ""
    echo "Next steps:"
    echo "  1. Reload Hyprland (or restart)"
    echo "  2. voice2text: press bind twice (mic → clipboard)"
    echo "  3. voice2text-stream: press bind twice (mic + desktop → ~/recordings/whisper-recordings/YYYY-MM-DD/transcript_N.txt)"
    echo ""
    print_info "Log (clipboard mode): \${XDG_RUNTIME_DIR:-/tmp}/voice2text.log"
    print_info "Stream diagnostics: STREAM_DEBUG=1 prints audio device listing to stderr."
    echo ""
    
    if ! [[ ":$PATH:" =~ :$INSTALL_DIR: ]]; then
        print_warning "~/.local/bin is not in PATH"
        print_info "Consider adding to ~/.bashrc or ~/.zshrc:"
        echo "  export PATH=\"\$HOME/.local/bin:\$PATH\""
    fi
    echo ""
}

################################################################################
# Main Installation Flow
################################################################################

main() {
    step_welcome
    step_check_system
    step_install_dependencies
    step_build_whisper_cpp
    step_download_model
    step_install_script
    step_test_setup
    step_hyprland_config
    step_finalize
}

# Run installation
main "$@"
