-- Animated GPU-canvas Node script: draws a full-quad animated WGSL gradient
-- driven by a uniform buffer rewritten every frame from `advance(self, seconds)`.
type Inputs = {
    speed: Input<number>,
    intensity: Input<number>,
    enabled: Input<boolean>,
}

return function(factoryContext): Node<Inputs>
    local context = factoryContext
    local canvas = nil
    local pixelRatio = 0
    local pipeline = nil
    local bindGroup = nil
    local ubo = nil
    local sampler = nil
    local elapsed = 0
    local scratch = buffer.create(16)

    local function ensureResources()
        if not context then
            return false
        end
        if not canvas then
            canvas = context:gpuCanvas()
        end
        if not canvas then
            return false
        end
        local ratio = context:pixelRatio()
        if ratio <= 0 then
            ratio = 1
        end
        if ratio ~= pixelRatio then
            pixelRatio = ratio
            canvas:resize(math.ceil(256 * ratio), math.ceil(256 * ratio))
        end
        if pipeline then
            return true
        end
        local shader = context:shader("shaders/gradient.wgsl")
        if not shader then
            return false
        end
        pipeline = GPUPipeline.new {
            vertex = shader,
            fragment = shader,
            vertexLayout = {},
            colorTargets = { { format = "rgba8unorm" } },
        }
        ubo = GPUBuffer.new { size = 16, usage = "uniform", data = scratch }
        local layout = GPUBindGroupLayout.new { groupIndex = 0, shader = shader }
        bindGroup = GPUBindGroup.new {
            layout = layout,
            ubos = { { slot = 0, buffer = ubo } },
        }
        return true
    end

    return {
        speed = 3.0,
        intensity = 1.0,
        enabled = true,
        init = function(self, initContext)
            context = initContext or context
            return ensureResources()
        end,
        advance = function(self, seconds)
            if self.enabled then
                elapsed = elapsed + seconds
            end
            return self.enabled
        end,
        draw = function(self, renderer)
            if not ensureResources() then
                return
            end
            buffer.writef32(scratch, 0, elapsed)
            buffer.writef32(scratch, 4, self.speed)
            buffer.writef32(scratch, 8, self.enabled and self.intensity or 0.0)
            buffer.writef32(scratch, 12, pixelRatio)
            ubo:write(scratch, 0)
            local pass = canvas:beginRenderPass {
                color = {
                    {
                        loadOp = "clear",
                        storeOp = "store",
                        clearColor = { 0, 0, 0, 1 },
                    },
                },
            }
            pass:setPipeline(pipeline)
            pass:setBindGroup(0, bindGroup)
            pass:draw(3)
            pass:finish()
            if not sampler then
                sampler = ImageSampler("clamp", "clamp", "nearest")
            end
            renderer:save()
            renderer:transform(Mat2D.withScale(1 / pixelRatio, 1 / pixelRatio))
            renderer:drawImage(canvas.image, sampler, "srcOver", 1.0)
            renderer:restore()
        end,
    }
end
