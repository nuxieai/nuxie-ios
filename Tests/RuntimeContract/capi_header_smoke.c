#include "nux_product_extension.h"
#include "nux_machine.h"

#include <stddef.h>
#include <stdint.h>

_Static_assert(NUX_CAPI_ABI_VERSION == 4, "unexpected portable ABI version");
_Static_assert(sizeof(NuxStatus) == sizeof(uint32_t), "status must be fixed-width");
_Static_assert(sizeof(struct NuxStringView) == 16, "unexpected string-view layout");
_Static_assert(sizeof(struct NuxPlayerStep) == 88, "unexpected player-step layout");
_Static_assert(sizeof(struct NuxRendererOutcome) == 48, "unexpected renderer outcome layout");
_Static_assert(sizeof(struct NuxMetalRenderOperation) == 72, "unexpected Metal operation layout");
_Static_assert(offsetof(struct NuxMetalRenderOperation, drawable) == 8, "drawable prefix moved");
_Static_assert(offsetof(struct NuxMetalRenderOperation, completion_context) == 24, "completion prefix moved");
_Static_assert(offsetof(struct NuxMetalRenderOperation, completion_callback) == 32, "completion callback moved");
_Static_assert(offsetof(struct NuxMetalRenderOperation, fit) == 40, "renderer-fit prefix moved");
_Static_assert(offsetof(struct NuxMetalRenderOperation, readback_buffer) == 48, "unexpected capture buffer offset");
_Static_assert(offsetof(struct NuxMetalRenderOperation, readback_bytes_per_row) == 56, "unexpected capture stride offset");
_Static_assert(offsetof(struct NuxMetalRenderOperation, layout_scale_factor) == 64, "unexpected layout scale offset");
_Static_assert(NUX_RENDERER_FIT_LAYOUT == 2, "unexpected layout renderer-fit value");
_Static_assert(NUX_RENDERER_FIT_NONE == 0, "unexpected raw renderer-fit value");
_Static_assert(NUX_RENDERER_FIT_CONTAIN_CENTER == 1, "unexpected contain renderer-fit value");

void typecheck_nux_capi(const uint8_t *bytes, size_t len) {
    struct NuxRenderer *renderer = NULL;
    struct NuxFile *file = NULL;
    struct NuxCapiResult *result = NULL;
    (void)nux_renderer_new_metal(1, 1, &renderer, &result);
    (void)nux_capi_result_free(result);

    result = NULL;
    (void)nux_file_import_metal(renderer, bytes, len, NULL, &file, &result);
    (void)nux_capi_result_free(result);
    (void)nux_file_free(file);

    struct NuxFileImportConfig config = {0};
    config.struct_size = (uint32_t)sizeof(config);
    file = NULL;
    result = NULL;
    (void)nux_product_file_import_configured(
        renderer, bytes, len, &config, &file, &result);
    (void)nux_capi_result_free(result);
    (void)nux_file_free(file);
    (void)nux_renderer_free(renderer);
    (void)nux_machine_closed(NULL, 0, 0);
}
