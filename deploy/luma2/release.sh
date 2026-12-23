# Shared by bundle.sh and check.sh for the internal Mac application.
readonly LUMA2_VERSION=2.5.0
readonly LUMA2_BUILD=41

# A glob alone cannot detect a source file omitted from a checkout.
require_luma2_scripts() {
    local file
    for file in Semantic/{encoder,embedding_gemma,faces,rtmpose,pose_metal,sam_body,sam_surface,mac_worker}.py; do
        if [[ ! -f "$file" || ! -s "$file" || -L "$file" ]]; then
            echo "Luma 2 缺少有效的推理脚本 $file" >&2
            return 1
        fi
    done
}
