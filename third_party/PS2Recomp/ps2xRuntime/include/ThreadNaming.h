#pragma once

#include <string_view>
#include <string>

#include <pthread.h>

namespace ThreadNaming
{
    inline void SetCurrentThreadName(std::string_view name)
    {
        pthread_setname_np(name.data());

    }
}
