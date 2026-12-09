// See rhi.h: backend names and the device factory.
#include "rhi/rhi.h"

#include <cctype>
#include <initializer_list>
#include <cstring>

namespace rhi
{
    const char *backendName(Backend backend)
    {
        switch (backend)
        {
        case Backend::Null: return "null";
        case Backend::Metal: return "Metal";
        }
        return "?";
    }

    bool backendFromName(const char *name, Backend &out)
    {
        if (!name)
            return false;
        char lower[16] = {};
        for (size_t i = 0; name[i] && i + 1 < sizeof(lower); ++i)
            lower[i] = static_cast<char>(std::tolower(static_cast<unsigned char>(name[i])));
        if (std::strcmp(lower, "null") == 0)
            out = Backend::Null;
        else if (std::strcmp(lower, "metal") == 0)
            out = Backend::Metal;
        else
            return false;
        return true;
    }

    bool backendBuilt(Backend backend)
    {
        switch (backend)
        {
        case Backend::Metal: return true;
        case Backend::Null: return true;
        default: return false;
        }
    }

    Backend defaultBackend()
    {
        return Backend::Metal;
    }

    int gpuId(uint32_t vendorId, uint32_t deviceId, int ordinal)
    {
        // FNV-1a over the three numbers: stable across starts, builds and backends; positive (a settings choice value)
        uint32_t h = 2166136261u;
        for (uint32_t v : {vendorId, deviceId, static_cast<uint32_t>(ordinal)})
            for (int i = 0; i < 4; ++i)
                h = (h ^ ((v >> (8 * i)) & 0xffu)) * 16777619u;
        const int id = static_cast<int>(h & 0x7fffffffu);
        return id ? id : 1;
    }

    void numberGpus(std::vector<Gpu> &gpus)
    {
        for (size_t i = 0; i < gpus.size(); ++i)
        {
            int ordinal = 0;
            for (size_t j = 0; j < i; ++j)
                if (gpus[j].vendorId == gpus[i].vendorId && gpus[j].deviceId == gpus[i].deviceId)
                    ++ordinal;
            gpus[i].id = gpuId(gpus[i].vendorId, gpus[i].deviceId, ordinal);
            if (ordinal)
                gpus[i].name += " #" + std::to_string(ordinal + 1);
        }
    }

    std::vector<Gpu> listGpus()
    {
        return listMetalGpus();
    }

    std::unique_ptr<Device> createDevice(const DeviceDesc &desc, std::string &error)
    {
        switch (desc.backend)
        {
        case Backend::Metal: return createMetalDevice(desc, error);
        case Backend::Null: return createNullDevice(desc, error);
        default: break;
        }
        error = std::string("the ") + backendName(desc.backend) + " renderer is not part of this build";
        return nullptr;
    }
}
