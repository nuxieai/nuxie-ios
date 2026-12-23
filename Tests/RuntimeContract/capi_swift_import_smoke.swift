import NuxC
import NuxMachineC

func typecheckNuxC(bytes: UnsafePointer<UInt8>, count: Int) {
    precondition(nux_capi_abi_version() == UInt32(NUX_CAPI_ABI_VERSION))
    var renderer: OpaquePointer?
    var file: OpaquePointer?
    var result: OpaquePointer?
    _ = nux_renderer_new_metal(1, 1, &renderer, &result)
    _ = nux_capi_result_free(result)

    result = nil
    _ = nux_file_new_empty_metal(renderer, 390, 844, &file, &result)
    _ = nux_capi_result_free(result)

    let shaderName = NuxStringView(data: nil, len: 0)
    _ = nux_product_file_register_shader(file, shaderName, bytes, count)
    _ = nux_file_free(file)
    _ = nux_renderer_free(renderer)

    var operation = NuxMetalRenderOperation()
    operation.struct_size = UInt32(MemoryLayout<NuxMetalRenderOperation>.size)
    operation.readback_buffer = nil
    operation.readback_bytes_per_row = 0
    operation.drawable_state = UInt32(NUX_METAL_DRAWABLE_STATE_TIMEOUT)
    operation.fit = UInt32(NUX_RENDERER_FIT_CONTAIN_CENTER)
    var outcome = NuxRendererOutcome()
    outcome.struct_size = UInt32(MemoryLayout<NuxRendererOutcome>.size)

    let emptyStr = NuxMachineC.NuxMachineStr(ptr: nil, len: 0)
    _ = emptyStr
    _ = NuxMachineC.nux_machine_closed(nil, 0, 0)
}
