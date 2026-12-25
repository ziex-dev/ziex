#include <algorithm>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

struct Shape {
    virtual ~Shape() = default;
    virtual int sides() const = 0;
};
struct Square : Shape {
    int sides() const override { return 4; }
};
struct Circle : Shape {
    int sides() const override { return 0; }
};

extern "C" const char *cpp_test() {
    static std::string out;
    std::map<std::string, int> counts;
    for (auto word : {"b", "a", "b"}) counts[word]++;
    for (auto &[word, n] : counts) out += word + "=" + std::string(n, '*') + " ";
    std::vector<std::shared_ptr<Shape>> shapes{std::make_shared<Square>(), std::make_shared<Circle>()};
    for (auto &shape : shapes) out += dynamic_cast<Square *>(shape.get()) ? "square " : "other ";
    std::string sorted = "wasm";
    std::sort(sorted.begin(), sorted.end());
    out += sorted;
    static const std::string local = std::to_string(-7) + " " + std::to_string(2.5);
    std::unordered_map<std::string, std::function<int(int)>> calls{{"double", [](int n) { return n * 2; }}};
    out += " " + local + " " + std::to_string(calls["double"](std::stoi("21")));
    return out.c_str();
}
