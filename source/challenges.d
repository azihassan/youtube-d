import std.json;
import std.net.curl : get;
import std.stdio;
import std.typecons : Tuple;
import std.conv : to, text;
import std.array : replace;
import std.file : readText, writeText = write;
import std.string : indexOf, split, toStringz, join, strip;
import std.regex : ctRegex, matchFirst, Captures, replaceAll;
import std.process : execute;

import helpers : matchOrFail, StdoutLogger, formatTitle, formatSuccess, formatError, formatWarning;

import html;
import quickjs;

//still breaks for invalid variable names like var 1e, but eeh close enough
enum JS_VAR_GROUP = `(\w|\$|_)+`;
enum JS_VAR = `(?:\w|\$|_)+`;

//todo move to separate js file so that it can be tweaked without recompiling
string injectFakes(string javascript)
{
    return (mixin("`" ~ import("fakes.js") ~ "`") ~ javascript)
        .replace("window.location.hostname", "WINDOW.location.hostname")
        .replace("window.location.href", "WINDOW.location.href");
}

struct SignatureCipherAlgorithm
{
    alias Step = Tuple!(string, ulong);

    string javascript;
    private StdoutLogger logger;
    string[string] obfuscatedStepFunctionNames;
    Step[] steps;

    alias InjectDescrambleFunction = string function(string, string);

    InjectDescrambleFunction[] challengeCallbacks = [
        (javascript, signatureCipher) {
            Captures!string match = javascript.matchFirst(ctRegex!(i`=($(JS_VAR))\((\d,)*?decodeURIComponent\($(JS_VAR)\.s\)\)`.text));
            if(match.empty)
            {
                return "";
            }
            string challengeName = match[1];
            string optionalFirstArgument = match[2].strip(",");
            if(optionalFirstArgument == "")
            {
                return javascript.replace("})(_yt_player);", "descramble=" ~ challengeName ~ "})(_yt_player);") ~ "var descrambled = encodeURIComponent(descramble(decodeURIComponent('" ~ signatureCipher ~ "')));";
            }
            return javascript.replace("})(_yt_player);", "descramble=" ~ challengeName ~ "})(_yt_player);") ~ "var descrambled = encodeURIComponent(descramble(" ~ optionalFirstArgument ~ ", decodeURIComponent('" ~ signatureCipher ~ "')));";
        },


        (javascript, signatureCipher) {
            Captures!string match = javascript.matchFirst(ctRegex!(i`(?:($(JS_VAR))\($(JS_VAR)\.url,$(JS_VAR)\.sp,$(JS_VAR)\.s\))`.text));
            if(match.empty)
            {
                return "";
            }
            string challengeName = match[1];

            //this decrypting function returns an object where the signature is embedded in object.W.s
            //we don't know what W is ahead of time, so we traverse the object's keys
            //we have to pass in 's' as a second argument to the function so that the decrypted signature is found in object.W.s, not object.W.x for example
            //note: filtering with anonymous function because duktape doesn't support arrow functions ):
            return javascript.replace("})(_yt_player);", "descramble=" ~ challengeName ~ "})(_yt_player);") ~ "var result = descramble('', 's', '" ~ signatureCipher ~ "'); var descrambled = Object.entries(result).filter(function(entry) { return entry[1] instanceof Object && entry[1].s !== undefined; })[0][1].s;";
        },

        (javascript, signatureCipher) {
            //let c=M_(42,4042,FU(24,3887,C.s))
            Captures!string firstStepMatch = javascript.matchFirst(ctRegex!(i`(let $(JS_VAR)=$(JS_VAR)\(\d+,\d+,$(JS_VAR)\(\d+,\d+,$(JS_VAR)\.s\)\))`.text));
            //Z[a[5]](G,My(53,4579,c))
            Captures!string secondStepMatch = javascript.matchFirst(ctRegex!(i`;$(JS_VAR)\[$(JS_VAR)\[\d+\]\]\($(JS_VAR),($(JS_VAR)\(\d+,\d+,$(JS_VAR)\))\)`.text));
            if(firstStepMatch.empty || secondStepMatch.empty)
            {
                return "";
            }
            //look into interpolation bug in third arg
            string firstStepMatchWithSignatureCipher = firstStepMatch[1].replaceAll(ctRegex!(r",\w+\.s\)\)"), `,"` ~ signatureCipher ~ `"))`);
            string payload = firstStepMatchWithSignatureCipher ~ ";" ~ "sig = " ~ secondStepMatch[1] ~ ";";
            return javascript.replace("})(_yt_player);", payload ~ "})(_yt_player);") ~ "var descrambled = sig;";
        },
    ];

    this(string javascript, StdoutLogger logger)
    {
        this.javascript = javascript;
        this.logger = logger;
    }

    //change this function to include the optional arguments
    //eg. ["Nta"] or ["Fp", "3")] or ["V0", "b.url", "b.sp", "b.s"]
    string handleChallenge(string modifiedJavascript, string signatureCipher)
    {
        foreach(callback; challengeCallbacks)
        {
            string result = callback(modifiedJavascript, signatureCipher);
            if(result != "")
            {
                return result;
            }
        }
        throw new Exception("Failed to find signatureCipher challenge name");
    }

    string decrypt(string signatureCipher)
    {
        string modifiedJavascript;
        try
        {
            modifiedJavascript = injectFakes(javascript);
            modifiedJavascript = handleChallenge(modifiedJavascript, signatureCipher);

            writeText("tmp2.js", modifiedJavascript);
            return evalJS(modifiedJavascript, "descrambled");
        }
        catch(Exception e)
        {
            logger.display("QJS failed: " ~ e.message);
            e.writeln();
            modifiedJavascript ~= "console.log(descrambled);";
            writeText("tmp2.js", modifiedJavascript);
            auto command = execute(["node", "tmp2.js"]);
            if(command.status == 0)
            {
                logger.display("signatureCipher solved by external node tmp2.js command: ", command.output);
                return command.output.strip();
            }
            logger.display(e.message.idup.formatWarning());
            logger.display("Failed to solve signatureCipher parameter, downloads might be rate limited".formatWarning());
            logger.displayVerbose(e.info.to!string.formatWarning());
            return signatureCipher;
        }
    }

    string parseEncryptionObject(string encryptionFunctionBody)
    {
        //function starts with X=X.split("") and ends with return X.join("")
        //eg: r=r[Y[14]](Y[19]);oV[Y[8]](r,30);oV[Y[8]](r,65);oV[Y[8]](r,2);return r[Y[3]](Y[19])
        string[] steps = encryptionFunctionBody.split(";");
        string encryptionObject = steps[1].matchOrFail!(`^(\w+?)`)();
        return javascript.matchOrFail(`(var ` ~ encryptionObject ~ `=\{(?:.|\s)+?\}\});`);
    }
}

unittest
{
    writeln("When video is VEVO song, should correctly decrypt video signature".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = SignatureCipherAlgorithm("tests/base.min.js".readText(), new StdoutLogger());
    string signature = algorithm.decrypt("L%3D%3DgKKNERRt_lv67W%3DvA4fU6N2qzrARSUbfqeXlAL827irDQICgwCLRfLgHEW2t5_GLJtRC-yoiR8sy0JR-uqLLRJlLJbgIQRw8JQ0qO1");
    assert(signature == "AOq0QJ8wRQIgbJLlJRLLqu-RJ0ys8Rioy-CRtJLG_5t2WEHgLfRLCwgCIQDri728L1lXeqfbUSRArzq2N6Uf4AvLW76vl_tRRENKKg%3D%3D");
}

unittest
{
    writeln("When video is VEVO song and player is 5b77d519, should correctly decrypt video signature".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = SignatureCipherAlgorithm("tests/5b77d519.js".readText(), new StdoutLogger());
    string signature = algorithm.decrypt("AIr%3DIr%3DIrg5t2EOs4ZBPETDqTCNkf7vH5D1%3Dnyay7ljoINmBywAEiAOlwos8WCcqQKDOCA5XUorfTmIqe9Y4DYBnBw6MxbIuJAhIgRwsSdQfJJ");
    assert(signature == "AJfQdSswRgIhAJuIbxM6wBnBYD4Y9eqImTJroUX5fCODKQqcCW8sowlOAiEAwyBmNIojl7yaynA1D5Hv7fkNCTqDTEPBZ4sOE2t5grI%3D");
}

unittest
{
    writeln("When video is VEVO song and player is 643afba4, should correctly decrypt video signature".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = SignatureCipherAlgorithm("tests/643afba4.js".readText(), new StdoutLogger());
    string actual = algorithm.decrypt("wIeAIeWIevIn2qCF3o_-dozs4AsiBA2qLk65K_qk1af9RaMEP3WEiAhvX2Hr%3Ddmpe_hDeRkbByG0xMfsm3wZt_Hcevx5Cx4uJAhIgRwsSdQfJA");
    string expected = "AJfQdSswRgIhAJu4xC5xvecH_tZw3msfMx0GyBbkReDh_epmd2rH2XvhAiEA3PEMaR9fa1kq_K56kLqWwBisA4szod-_o3FCq2nIveI%3D";
    assert(actual == expected, expected ~ " != " ~ actual);
}

unittest
{
    writeln("When video is VEVO song and player is 6450230e, should correctly decrypt video signature".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = SignatureCipherAlgorithm("tests/6450230e.js".readText(), new StdoutLogger());
    string actual = algorithm.decrypt("7JAQdSswRQIgTFkcmxRGlqPV7JpWHmq87SG4mDkD-dcSLKIcRReLNAMCIQCQv8fJjfJNNkIWlolE0fdqIc8EzfC__Yai7zM__GjMcA%3D%3D");
    string expected = "AJfQdSswRQIgTFkcmxRGlqPV7JpWHm787SG4mDkD-dcSLKIcRReLNAMCIQCQv8fJjqJNNkIWlolE0fdqIc8EzfC__Yai7zM__GjMcA%3D%3D";
    assert(actual == expected, expected ~ " != " ~ actual);
}

struct ThrottlingAlgorithm
{
    alias Step = Tuple!(string, ulong);

    string javascript;
    private StdoutLogger logger;

    this(string javascript, StdoutLogger logger)
    {
        this.javascript = javascript;
        this.logger = logger;
    }

    Captures!string findChallengeName()
    {
        auto regexes = [
            ctRegex!(`\w+\.\w+\[\d+\]\]\)var \w+=(\w+)\((\d+),(\d+),\w+\);`),
            ctRegex!(`\)var \w+=(\w+)\((\d+),(\d+),\w+\);return \w+\}`),

            //base.min.js
            //ima=function(a){var b=a.split(""),
            //var Rta=[ima]
            ctRegex!(`(.{3})=function\(\w\)\{var \w=\w\.split`),

            //efh=function(r){var V=r[Y[14]](Y[19]),...return V[Y[3]](Y[19])};
            //var GqO=[efh]

            //$EK=function(p){var y=p[G[59]](G[11]),...return y[G[54]](G[11])};
            //var HjQ=[$EK]
            ctRegex!(`var .{3}=\[((?:\w|\$|_){3})\]`),
            ctRegex!(`.\.url=(...)\(.\.url\)`),
        ];
        foreach(regex; regexes)
        {
            Captures!string match = javascript.matchFirst(regex);
            if(!match.empty)
            {
               return match;
            }
        }
        throw new Exception("Failed to find N param challenge name");
    }

    string injectDescrambleFunction(string javascript, string challengeName, string n, string fakeUrl)
    {
        string argument = fakeUrl != "" ? fakeUrl : n;
        return javascript.replace("})(_yt_player);", "descramble=" ~ challengeName ~ "})(_yt_player);") ~ "var descrambled = descramble('" ~ argument ~ "');";
    }

    string injectDescrambleFunction(string javascript, string challengeName, string n, int a, int b)
    {
        string fakeObject = i`{"A":"https://local","C":true,"scheme":"https","path":"/videoplayback","B":"","j":{"n":"$(n)"},"url":"", set: function(key, val) { this[key] = val; }}`.text;
        return javascript.replace("})(_yt_player);", i`descramble=$(challengeName)})(_yt_player); var fakeObject = $(fakeObject); descramble($(a), $(b), fakeObject); var descrambled = fakeObject.n;`.text);
    }

    string solve(string n, bool shouldFakeUrl = false)
    {
        //99f55c01 expects N param to be passed as /n/XXXX, so we fabricate a minimal fake URL that satisfies the descrambling function's required format
        string[] fakeUrlParts = ["https://www.googlevideo.com/n/", n, "/videoplayback?n=" ~ n];
        string modifiedJavascript;
        try
        {
            Captures!string challengeMatch = findChallengeName();
            string challengeName = challengeMatch[1];
            modifiedJavascript = injectFakes(javascript);
            if(challengeMatch.length > 2)
            {
                modifiedJavascript = injectDescrambleFunction(modifiedJavascript, challengeName, n, challengeMatch[2].to!int, challengeMatch[3].to!int);
            }
            else
            {
                modifiedJavascript = injectDescrambleFunction(modifiedJavascript, challengeName, n, shouldFakeUrl ? fakeUrlParts.join("") : "");
            }
            writeText("tmp.js", modifiedJavascript);

            string result = evalJS(modifiedJavascript, "descrambled");
            //99f55c01 expects N param to be passed as /n/XXXX and we injected it as such in injectDescrambleFunction
            //now we restore it by parsing it out of the fake URL
            return shouldFakeUrl ? result.replace(fakeUrlParts[0], "").replace(fakeUrlParts[2], "") : result;
        }
        catch(Exception e)
        {
            logger.display("QJS failed: " ~ e.message);
            e.writeln();
            modifiedJavascript ~= "console.log(descrambled);";
            writeText("tmp.js", modifiedJavascript);
            auto command = execute(["node", "tmp.js"]);
            if(command.status == 0)
            {
                logger.display("N parameter solved by external node tmp.js command: ", command.output);
                string result = command.output.strip();
                return shouldFakeUrl ? result.replace(fakeUrlParts[0], "").replace(fakeUrlParts[2], "") : result;
            }
            logger.display(e.message.idup.formatWarning());
            logger.display("Failed to solve N parameter, downloads might be rate limited".formatWarning());
            logger.displayVerbose(e.info.to!string.formatWarning());
            return n;
        }
    }
}

unittest
{
    writeln("Should parse challenge".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/base.min.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "ima", algorithm.findChallengeName()[1] ~ " != ima");

    string expected = "BXfVEoYTXMkKsg";
    string actual = algorithm.solve("TVXfDeJvgqqwQZo");

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse new challenge".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/717a6f94.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "bma", algorithm.findChallengeName()[1] ~ " != bma");

    string expected = "vDwB7sNN_ZK_8w";
    string actual = algorithm.solve("kVFjC9ssz1cOv88r");

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should solve challenge with unusual characters in it".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/a960a0cb.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "$la", algorithm.findChallengeName()[1] ~ " != $la");

    string expected = "CJ6mFweU_U3YMQ";
    string actual = algorithm.solve("lTCmja7irJFW2HwaD");

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js 3bb1f723".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/3bb1f723.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "bE7", algorithm.findChallengeName()[1] ~ " != bE7");

    string expected = "AV62lAMNaE7dFw";
    string actual = algorithm.solve("dQHBl4-fgbfRe1kiGG");

    assert(expected == actual, expected ~ " != " ~ actual);
}


unittest
{
    writeln("Should parse challenge in base.js 643afba4".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/643afba4.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "qce", algorithm.findChallengeName()[1] ~ " != qce");

    string expected = "og_-7K1fQ-5hMQ";
    string actual = algorithm.solve("So7m-jC7RrxI3eRZ");

    assert(expected == actual, expected ~ " != " ~ actual);
}


unittest
{
    writeln("Should parse challenge in base.js 4fcd6e4a".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/4fcd6e4a.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "Frb", algorithm.findChallengeName()[1] ~ " != Frb");

    string expected = "lG-0exgkM6bN-g";
    string actual = algorithm.solve("uj-MEVJQ7YTWzttOd");

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js 6450230e".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/6450230e.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "efh", algorithm.findChallengeName()[1] ~ " != efh");

    string expected = "Cn3MWNPkjgFyRg";
    string actual = algorithm.solve("G_lCLKGEWvaMaqex");

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js 612f74a3.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/612f74a3.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "$EK", algorithm.findChallengeName()[1] ~ " != $EK");

    string expected = "EQwmx-JXjcErOg";
    string actual = algorithm.solve("omEUhojTKoiJFceUf");

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js a61444a1.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/a61444a1.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "wBF", algorithm.findChallengeName()[1] ~ " != wBF");

    string expected = "COPjko6B96qp8w";
    string actual = algorithm.solve("f_sfmyVVVeUZxuvx");

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("When video is VEVO song, should correctly decrypt video signature".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = SignatureCipherAlgorithm("tests/29a37ef6.js".readText(), new StdoutLogger());

    string actual = algorithm.decrypt("wIeAIeWIevIn2qCF3o_-dozs4AsiBA2qLk65K_qk1af9RaMEP3WEiAhvX2Hr%3Ddmpe_hDeRkbByG0xMfsm3wZt_Hcevx5Cx4uJAhIgRwsSdQfJA");
    string expected = "iAIeWIevIn2qCF3o_-dozs4AskBA2qLk65K_qk1af9RaMEP3WEiAhvXHer%3Ddmpe_hDeR2bByG0xMfsm3wZt_Hcevx5Cx4uJAhIgRwsSdQfJA";

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("When video is VEVO song, should correctly decrypt video signature in base.js 8650557.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = SignatureCipherAlgorithm("tests/87644c66.js".readText(), new StdoutLogger());

    string actual = algorithm.decrypt("%3D%3DQZpiVjqkTmqUZtelcE3NAhh0Q5a0GMEYRcjhf_9SI_MDQICkMKZA5UNNKI-gNDNYOpWJlVASQtzLO3WVFexrbHS4qVgIQRwsSdQfJp");
    string expected = "AJfQdSswRQIgVqpSHbrxeFVW3OLztQSAVlJWpOYNDNg-IKNNU54ZKMkCIQDM_IS9_fhjcRYEMG0a5Q0hhAN3EcletZUqmTkqjVipZQ%3D%3D";

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js 3062cec8.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/3062cec8.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "EuO", algorithm.findChallengeName()[1] ~ " != EuO");

    string expected = "aXtqvScqyMQNhg";
    string actual = algorithm.solve("POgLT81CGkQw4dNl");

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js 4e51e895.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/4e51e895.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "k90", algorithm.findChallengeName()[1] ~ " != k90");

    string expected = "WOzMLbCkAi2gbQ";
    string actual = algorithm.solve("Bh4J-oo8NnHxOIsvX");

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js 6c5cb4f4.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/6c5cb4f4.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "iaU", algorithm.findChallengeName()[1] ~ " != iaU");

    string expected = "7QBqIDVmMRQMDQ";
    string actual = algorithm.solve("fuYjRvOmC35Q8SEA", true);

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js 99f55c01.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/99f55c01.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "xFY", algorithm.findChallengeName()[1] ~ " != xFY");

    string expected = "KenauEuQwP";
    string actual = algorithm.solve("VWfyv4PsZTsBGpID", true);

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("When video is VEVO song, should correctly decrypt video signature in base.js 6c5cb4f4.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = SignatureCipherAlgorithm("tests/6c5cb4f4.js".readText(), new StdoutLogger());

    string actual = algorithm.decrypt("D%3D6%3D%3DQxB7T%3D0HcDzEY48727NT1_zvKe3Rl7SW7jp6QHU0PXwDQICMv6sm66gRAu3n6x5BQxu-hYhQ4IRZ7LHkcrX5WQOEjWgIQRw4MNqEHn");
    string expected = "AHEqNM4wRQIgWjEOQW5XrckHL7ZRI4QhYh-uxQB5x6n3unRg6Dms6vMCIQDwXP0UHQ6pj7WS7lR3eKvz_1TN72784YEzDcH06T7BxQ%3D%3D";

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js 4b0d80ee.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/4b0d80ee.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "S_u", algorithm.findChallengeName()[1] ~ " != S_u");

    string expected = "gyTyecR6ZYLWbw";
    string actual = algorithm.solve("UShBl_A9tB4eQGS", true);

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("When video is VEVO song, should correctly decrypt video signature in base.js 22cb88bc.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = SignatureCipherAlgorithm("tests/22cb88bc.js".readText(), new StdoutLogger());

    string actual = algorithm.decrypt("%3D%3D%3D%3D%3Dwk3w_dKOlUzoy3zHtpp0BPHWNXHg9rptiMYPIvw8mT1DQIC4IL3UkGGmRDK65vQQ2WQYb3qCbU2FleheYKQA1dBtscgIQRwYJ2s0EUEtUEt");
    string expected = "AE0s2JYwRQIgcstBd1UQKYehelF2tbCq3bYQW2QQv56KDRmGGkU3LI4CIQD1Tm8wvIPYMitpr9gHXNWHPB0pptHz3yozUlOKd_w3kw%3D%3D";

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("When video is VEVO song, should correctly decrypt video signature in base.js 21090930.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = SignatureCipherAlgorithm("tests/21090930.js".readText(), new StdoutLogger());

    string actual = algorithm.decrypt("cAEVAE0s2JYwRAIgIV7GMnVRenPPAkFRJ1khA9wK3ANLrS06GV6bDhGdV48CIC1i8xmOe6U4uTW7NVNclFGM5huuVe4jvEQOSdvTNlSG");
    string expected = "AE0s2JYwRAIgIV7GMnVRenPPAkFRJ1mhh9wK3ANLrS06GV6bDcGdk48CIC1i8xVOe6U4uTW7NVNclFGM5huuVe4jvEQOSdvTNlSG";

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js e03ac44d.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/e03ac44d.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "jsa", algorithm.findChallengeName()[1] ~ " != jsa");

    string expected = "_PjlFgD9I7bfDQ";
    string actual = algorithm.solve("WZev_WikQ2t3NDIH", true);

    assert(expected == actual, expected ~ " != " ~ actual);
}

unittest
{
    writeln("Should parse challenge in base.js e03ac44d-mweb.js".formatTitle());
    scope(success) writeln("OK\n".formatSuccess());
    auto algorithm = ThrottlingAlgorithm("tests/e03ac44d-mweb.js".readText(), new StdoutLogger());
    assert(algorithm.findChallengeName()[1] == "Xb", algorithm.findChallengeName()[1] ~ " != Xb");

    string expected = "xTsHcS5wqcXfhQ";
    string actual = algorithm.solve("Ihde97hKvdroJEzQ", true);

    assert(expected == actual, expected ~ " != " ~ actual);
}
